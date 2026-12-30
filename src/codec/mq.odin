// Shared MQ Arithmetic Decoder (ITU-T T.88 Annex E & ISO/IEC 15444-1 Annex C).
package haydee_codec

@(private)
MQ_State :: struct {
	qe:         u16,
	nmps:       u8,
	nlps:       u8,
	switch_mps: u8,
}

// Standard 47-entry probability estimation table (ITU-T T.88 Table E.1 / ISO 15444-1 Table C.2).
@(private, rodata)
_MQ_TABLE := [47]MQ_State{
	{0x5601,  1,  1, 1}, //  0
	{0x3401,  2,  6, 0}, //  1
	{0x1801,  3,  9, 0}, //  2
	{0x0AC1,  4, 12, 0}, //  3
	{0x0521,  5, 29, 0}, //  4
	{0x0221, 38, 33, 0}, //  5
	{0x5601,  7,  6, 1}, //  6
	{0x5401,  8, 14, 0}, //  7
	{0x4801,  9, 14, 0}, //  8
	{0x3801, 10, 14, 0}, //  9
	{0x3001, 11, 17, 0}, // 10
	{0x2401, 12, 18, 0}, // 11
	{0x1C01, 13, 20, 0}, // 12
	{0x1601, 29, 21, 0}, // 13
	{0x5601, 15, 14, 1}, // 14
	{0x5401, 16, 14, 0}, // 15
	{0x5101, 17, 15, 0}, // 16
	{0x4801, 18, 16, 0}, // 17
	{0x3801, 19, 17, 0}, // 18
	{0x3401, 20, 18, 0}, // 19
	{0x3001, 21, 19, 0}, // 20
	{0x2801, 22, 19, 0}, // 21
	{0x2401, 23, 20, 0}, // 22
	{0x2201, 24, 21, 0}, // 23
	{0x1C01, 25, 22, 0}, // 24
	{0x1801, 26, 23, 0}, // 25
	{0x1601, 27, 24, 0}, // 26
	{0x1401, 28, 25, 0}, // 27
	{0x1201, 29, 26, 0}, // 28
	{0x1101, 30, 27, 0}, // 29
	{0x0AC1, 31, 28, 0}, // 30
	{0x09C1, 32, 29, 0}, // 31
	{0x08A1, 33, 30, 0}, // 32
	{0x0521, 34, 31, 0}, // 33
	{0x0441, 35, 32, 0}, // 34
	{0x02A1, 36, 33, 0}, // 35
	{0x0221, 37, 34, 0}, // 36
	{0x0141, 38, 35, 0}, // 37
	{0x0111, 39, 36, 0}, // 38
	{0x0085, 40, 37, 0}, // 39
	{0x0049, 41, 38, 0}, // 40
	{0x0025, 42, 39, 0}, // 41
	{0x0015, 43, 40, 0}, // 42
	{0x0009, 44, 41, 0}, // 43
	{0x0005, 45, 42, 0}, // 44
	{0x0001, 45, 43, 0}, // 45
	{0x5601, 46, 46, 0}, // 46 (uniform non-adaptive context)
}

@(private)
MQ_Context :: struct {
	state: u8, // 0..46
	mps:   u8, // 0 or 1
}

@(private)
MQ_Decoder :: struct {
	data:        []u8,
	pos:         int, // Index of next byte to read (or len(data) when past end)
	c:           u32,
	a:           u32,
	ct:          u32,
	b:           u8,
	eof_byteins: u32, // Count of synthetic 0xFF byteins performed past end of data
}

@(private)
mq_init :: proc "contextless" (mq: ^MQ_Decoder, data: []u8) {
	mq.data = data
	mq.pos = 0
	if len(data) > 0 {
		mq.b = data[0]
		mq.pos = 1
	} else {
		mq.b = 0xFF
	}
	mq.c = u32(mq.b) << 16
	_mq_bytein(mq)
	mq.c <<= 7
	mq.ct -= 7
	mq.a = 0x8000
}

@(private)
_mq_bytein :: #force_inline proc "contextless" (mq: ^MQ_Decoder) {
	if mq.b == 0xFF {
		if mq.pos >= len(mq.data) {
			mq.eof_byteins += 1
			mq.c += 0xFF00
			mq.ct = 8
			return
		}
		b1 := mq.data[mq.pos]
		if b1 > 0x8F {
			mq.c += 0xFF00
			mq.ct = 8
			// Marker reached: count repeated marker stalls at EOF / infinite stall guard.
			mq.eof_byteins += 1
		} else {
			mq.b = b1
			mq.pos += 1
			mq.c += u32(mq.b) << 9
			mq.ct = 7
		}
	} else {
		if mq.pos < len(mq.data) {
			mq.b = mq.data[mq.pos]
			mq.pos += 1
		} else {
			mq.b = 0xFF
			mq.eof_byteins += 1
		}
		mq.c += u32(mq.b) << 8
		mq.ct = 8
	}
}

@(private)
mq_decode :: #force_inline proc "contextless" (mq: ^MQ_Decoder, cx: ^MQ_Context) -> u8 {
	st := _MQ_TABLE[cx.state]
	qe := u32(st.qe)
	mq.a -= qe
	d: u8

	chigh := mq.c >> 16
	if chigh < qe {
		// Lower subinterval [0, Qe): width Qe (MPS when A_new < Qe, else LPS).
		if mq.a < qe {
			d = cx.mps
			cx.state = st.nmps
		} else {
			d = 1 - cx.mps
			if st.switch_mps != 0 {
				cx.mps = 1 - cx.mps
			}
			cx.state = st.nlps
		}
		mq.a = qe
		// RENORMD
		for (mq.a & 0x8000) == 0 {
			if mq.ct == 0 {
				_mq_bytein(mq)
			}
			mq.a <<= 1
			mq.c <<= 1
			mq.ct -= 1
		}
		return d
	}

	// Upper subinterval [Qe, A_old): width A_new = A_old - Qe.
	mq.c -= qe << 16
	if (mq.a & 0x8000) == 0 {
		if mq.a < qe {
			d = 1 - cx.mps
			if st.switch_mps != 0 {
				cx.mps = 1 - cx.mps
			}
			cx.state = st.nlps
		} else {
			d = cx.mps
			cx.state = st.nmps
		}
		// RENORMD
		for (mq.a & 0x8000) == 0 {
			if mq.ct == 0 {
				_mq_bytein(mq)
			}
			mq.a <<= 1
			mq.c <<= 1
			mq.ct -= 1
		}
		return d
	}
	return cx.mps
}
