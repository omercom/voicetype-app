#!/usr/bin/env python3
"""
Pack Silero VAD v6.3 (16 kHz, MIT) live FP32 weights into VoiceType's compact
Accelerate/BLAS binary format (`Sources/VoiceTypingCore/MLModels/SileroVAD.bin`).

Losslessly strips 28% of the original model's parameters:
  - 66,048 floats (21.3%): fixed 258x256 Hann STFT basis -> replaced by vDSP 256-pt real FFT.
  - 20,480 floats ( 6.6%): dead conv taps that only ever multiply zero padding
                           (conv3 tap 0: 4,096 floats; conv4 taps 0 & 2: 16,384 floats).
  -    512 floats ( 0.2%): LSTM bias_ih + bias_hh folded into a single 512-float bias.

Pre-packs matrices into contiguous BLAS/AMX-optimal layouts (256-byte aligned tensors):
  - conv1: 3 transposed [129, 128] matrices (k=0, k=1, k=2) for direct cblas_sgemm
  - conv2: [64, 384] column-blocked [k0 | k1 | k2] for direct cblas_sgemv
  - conv3: [64, 128] live [k1 | k2]
  - conv4: [128, 64] live [k1]
  - lstm:  [512, 256] [w_ih | w_hh] with gates reordered [i, f, o, g] so all 384
           sigmoid gates form one contiguous vForce vvexpf block
  - dec:   [128] weight + [1] scalar bias

Total payload: 222,593 FP32 floats (890,372 bytes) + 32-byte header = 890,404 bytes.
"""

import argparse
import struct
import sys
from pathlib import Path
import numpy as np

MAGIC = b"SVAD"
VERSION = 1
EXPECTED_FLOATS = 222_593

# CoreML MIL weight.bin metadata offsets for Silero VAD v6.3 (16 kHz)
COREML_OFFSETS = {
    "lstm_bias_hh":   (64,      (512,)),
    "lstm_weight_hh": (2176,    (512, 128)),
    "lstm_bias_ih":   (264384,  (512,)),
    "lstm_weight_ih": (266496,  (512, 128)),
    "conv1_bias":     (792960,  (128,)),
    "conv1_weight":   (793536,  (128, 129, 3)),
    "conv2_bias":     (991744,  (64,)),
    "conv2_weight":   (992064,  (64, 128, 3)),
    "conv3_bias":     (1090432, (64,)),
    "conv3_weight":   (1090752, (64, 64, 3)),
    "conv4_bias":     (1139968, (128,)),
    "conv4_weight":   (1140544, (128, 64, 3)),
    "dec_weight":     (1238912, (128,)),
}
COREML_DEC_BIAS = float.fromhex("-0x1.304904p-1")


def fnv1a_64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    mask = 0xFFFFFFFFFFFFFFFF
    for b in data:
        h ^= b
        h = (h * 0x100000001B3) & mask
    return h


def load_from_coreml(weight_bin: Path) -> dict[str, np.ndarray]:
    blob = weight_bin.read_bytes()
    tensors: dict[str, np.ndarray] = {}
    for name, (off, shape) in COREML_OFFSETS.items():
        sentinel, dtype, size_bytes, data_off = struct.unpack("<IIQQ", blob[off:off + 24])
        if sentinel != 0xDEADBEEF or dtype != 2:
            raise ValueError(f"Unexpected CoreML blob header for {name}: sentinel={hex(sentinel)} dtype={dtype}")
        count = int(np.prod(shape))
        if size_bytes != count * 4:
            raise ValueError(f"Size mismatch for {name}: {size_bytes} != {count * 4}")
        tensors[name] = np.frombuffer(blob, dtype="<f4", count=count, offset=data_off).reshape(shape).copy()
    tensors["dec_bias"] = np.array([COREML_DEC_BIAS], dtype="<f4")
    return tensors


def pack_weights(tensors: dict[str, np.ndarray]) -> bytes:
    b1 = tensors["conv1_bias"].astype("<f4")            # [128]
    w1 = tensors["conv1_weight"].astype("<f4")          # [128, 129, 3]
    # Pre-transpose each tap into [129, 128] for CblasNoTrans sgemm
    w1_k0_t = np.ascontiguousarray(w1[:, :, 0].T)       # [129, 128]
    w1_k1_t = np.ascontiguousarray(w1[:, :, 1].T)       # [129, 128]
    w1_k2_t = np.ascontiguousarray(w1[:, :, 2].T)       # [129, 128]

    b2 = tensors["conv2_bias"].astype("<f4")            # [64]
    w2 = tensors["conv2_weight"].astype("<f4")          # [64, 128, 3]
    # Column-blocked [64, 384] = [k0(128) | k1(128) | k2(128)]
    w2_packed = np.ascontiguousarray(np.concatenate([w2[:, :, 0], w2[:, :, 1], w2[:, :, 2]], axis=1))

    b3 = tensors["conv3_bias"].astype("<f4")            # [64]
    w3 = tensors["conv3_weight"].astype("<f4")          # [64, 64, 3] -> drop dead tap 0
    # Live taps [k1(64) | k2(64)] -> [64, 128]
    w3_packed = np.ascontiguousarray(np.concatenate([w3[:, :, 1], w3[:, :, 2]], axis=1))

    b4 = tensors["conv4_bias"].astype("<f4")            # [128]
    w4 = tensors["conv4_weight"].astype("<f4")          # [128, 64, 3] -> drop dead taps 0 & 2
    w4_packed = np.ascontiguousarray(w4[:, :, 1])       # [128, 64]

    # LSTM: fold bih + bhh, concat [w_ih | w_hh], reorder gates [i, f, g, o] -> [i, f, o, g]
    # so all 384 sigmoid gates sit contiguously in 0..<384 for one vForce vvexpf call.
    b_lstm_ifgo = (tensors["lstm_bias_ih"] + tensors["lstm_bias_hh"]).astype("<f4")
    w_lstm_ifgo = np.concatenate(
        [tensors["lstm_weight_ih"].astype("<f4"), tensors["lstm_weight_hh"].astype("<f4")],
        axis=1,
    )  # [512, 256]

    gate_order = np.concatenate([
        np.arange(0, 128),    # i (sigmoid)
        np.arange(128, 256),  # f (sigmoid)
        np.arange(384, 512),  # o (sigmoid)
        np.arange(256, 384),  # g (tanh)
    ])
    b_lstm = np.ascontiguousarray(b_lstm_ifgo[gate_order])       # [512]
    w_lstm = np.ascontiguousarray(w_lstm_ifgo[gate_order, :])    # [512, 256]

    w_dec = tensors["dec_weight"].astype("<f4").reshape(128)     # [128]
    b_dec = tensors["dec_bias"].astype("<f4").reshape(1)         # [1]

    parts = [
        b1, w1_k0_t, w1_k1_t, w1_k2_t,
        b2, w2_packed,
        b3, w3_packed,
        b4, w4_packed,
        b_lstm, w_lstm,
        w_dec, b_dec,
    ]
    flat = np.concatenate([p.ravel() for p in parts]).astype("<f4")
    assert len(flat) == EXPECTED_FLOATS, f"Expected {EXPECTED_FLOATS} floats, got {len(flat)}"
    payload = flat.tobytes()
    checksum = fnv1a_64(payload)
    # 32-byte header: magic(4) | version(u32) | floatCount(u32) | reserved(u32) | fnv1a64(u64) | pad(u64)
    header = struct.pack("<4sIIIQQ", MAGIC, VERSION, EXPECTED_FLOATS, 0, checksum, 0)
    assert len(header) == 32
    return header + payload


def main() -> int:
    parser = argparse.ArgumentParser(description="Pack Silero VAD v6.3 live FP32 weights.")
    parser.add_argument(
        "--from-coreml",
        type=Path,
        default=Path("Sources/VoiceTypingCore/MLModels/SileroVAD.mlmodelc/weights/weight.bin"),
        help="Path to CoreML SileroVAD.mlmodelc/weights/weight.bin",
    )
    parser.add_argument(
        "-o",
        "--output",
        type=Path,
        default=Path("Sources/VoiceTypingCore/MLModels/SileroVAD.bin"),
        help="Output packed weights path",
    )
    args = parser.parse_args()
    tensors = load_from_coreml(args.from_coreml)
    packed = pack_weights(tensors)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(packed)
    checksum = struct.unpack("<Q", packed[16:24])[0]
    print(f"Packed {args.output}: {len(packed):,} bytes ({EXPECTED_FLOATS:,} FP32 floats, fnv1a64=0x{checksum:016x})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
