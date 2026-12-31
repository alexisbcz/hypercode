// Ported from vscode/src/vs/base/common/uint.ts (MIT)
package base

MAX_SAFE_SMALL_INTEGER :: 1 << 30 // MAX SMI (SMall Integer) as defined in v8
MIN_SAFE_SMALL_INTEGER :: -(1 << 30)
MAX_UINT_8 :: 255
MAX_UINT_16 :: 65535
MAX_UINT_32 :: 4294967295
UNICODE_SUPPLEMENTARY_PLANE_BEGIN :: 0x010000

// Clamps.
to_uint8 :: proc(v: int) -> u8 {return u8(clamp(v, 0, MAX_UINT_8))}

// Clamps. Upstream's `| 0` makes values from 2^31 on negative; here they stay positive.
to_uint32 :: proc(v: int) -> u32 {return u32(clamp(v, 0, MAX_UINT_32))}
