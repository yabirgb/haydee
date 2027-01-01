package test_haydee_codec

import "core:mem"
import "core:testing"
import codec "../../../src/codec"

// Minimal 2x2 RGBA8 PNG (non-interlaced, filter=0, zlib stored deflate block).
// Pixels: (255,0,0,255), (0,255,0,128), (0,0,255,255), (255,255,255,0)
@(private="file")
_TEST_PNG_2X2_RGBA := [?]u8{
	// Signature
	137, 80, 78, 71, 13, 10, 26, 10,
	// IHDR (len=13)
	0, 0, 0, 13, 'I', 'H', 'D', 'R',
	0, 0, 0, 2, // width = 2
	0, 0, 0, 2, // height = 2
	8, 6, 0, 0, 0, // bit_depth=8, color_type=6 (RGBA), comp=0, filt=0, interlace=0
	0, 0, 0, 0, // CRC (ignored by minimal decoder)
	// IDAT (len=29): zlib(78 01) + stored deflate(01 12 00 ED FF + 18 raw bytes) + adler32(4 bytes)
	// Raw scanlines (2 rows * (1 filter byte + 8 pixel bytes) = 18 bytes):
	// Row 0: 0,  255,0,0,255,  0,255,0,128
	// Row 1: 0,  0,0,255,255,  255,255,255,0
	0, 0, 0, 29, 'I', 'D', 'A', 'T',
	0x78, 0x01,
	0x01, 0x12, 0x00, 0xED, 0xFF,
	0, 255, 0, 0, 255, 0, 255, 0, 128,
	0, 0, 0, 255, 255, 255, 255, 255, 0,
	0x43, 0xD3, 0x08, 0x79, // Adler-32 of the 18 raw bytes
	0, 0, 0, 0, // CRC
	// IEND (len=0)
	0, 0, 0, 0, 'I', 'E', 'N', 'D',
	0, 0, 0, 0,
}

@(test)
test_png_decode_rgba_2x2 :: proc(t: ^testing.T) {
	img, err := codec.decode_png(_TEST_PNG_2X2_RGBA[:])
	defer delete(img.rgba)
	testing.expect_value(t, err, codec.Error.None)
	testing.expect_value(t, img.width, 2)
	testing.expect_value(t, img.height, 2)
	testing.expect_value(t, len(img.rgba), 16)

	// (0,0) = red
	testing.expect_value(t, img.rgba[0], u8(255))
	testing.expect_value(t, img.rgba[1], u8(0))
	testing.expect_value(t, img.rgba[2], u8(0))
	testing.expect_value(t, img.rgba[3], u8(255))

	// (1,0) = semi-transparent green
	testing.expect_value(t, img.rgba[4], u8(0))
	testing.expect_value(t, img.rgba[5], u8(255))
	testing.expect_value(t, img.rgba[6], u8(0))
	testing.expect_value(t, img.rgba[7], u8(128))

	// (1,1) = transparent white
	testing.expect_value(t, img.rgba[12], u8(255))
	testing.expect_value(t, img.rgba[13], u8(255))
	testing.expect_value(t, img.rgba[14], u8(255))
	testing.expect_value(t, img.rgba[15], u8(0))
}

@(test)
test_png_invalid_and_truncated :: proc(t: ^testing.T) {
	bad_sig := [40]u8{0 = 1, 1 = 2, 2 = 3, 3 = 4}
	_, err1 := codec.decode_png(bad_sig[:])
	testing.expect_value(t, err1, codec.Error.Invalid_Data)

	_, err2 := codec.decode_png(_TEST_PNG_2X2_RGBA[:16])
	testing.expect_value(t, err2, codec.Error.Truncated_Input)
}

@(test)
test_png_overflow_and_temp_allocator_clean :: proc(t: ^testing.T) {
	// 1. Dimensions that fit max_pixels check if signed overflow occurs on row/pixel multiply must reject cleanly.
	huge_png: [len(_TEST_PNG_2X2_RGBA)]u8 = _TEST_PNG_2X2_RGBA
	// Overwrite width = 0x4000_0000, height = 4 inside IHDR bytes 16..23
	huge_png[16], huge_png[17], huge_png[18], huge_png[19] = 0x40, 0x00, 0x00, 0x00
	huge_png[20], huge_png[21], huge_png[22], huge_png[23] = 0x00, 0x00, 0x00, 0x04
	_, herr := codec.decode_png(huge_png[:], max(int))
	testing.expect_value(t, herr, codec.Error.Output_Budget_Exceeded)

	// 2. Normal decode_png must NOT allocate IDAT/raw buffers on context.temp_allocator.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	img: codec.PNG_Image
	perr: codec.Error
	{
		context.temp_allocator = mem.tracking_allocator(&track)
		img, perr = codec.decode_png(_TEST_PNG_2X2_RGBA[:])
	}
	defer delete(img.rgba)
	testing.expect_value(t, perr, codec.Error.None)
	testing.expect_value(t, track.peak_memory_allocated, 0)
}
