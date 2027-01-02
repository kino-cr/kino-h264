module Kino::H264
  # Pure-Crystal ITU-T H.264 Section 9.3 CABAC arithmetic decoder and
  # syntax-element binarization decoder for Main & High profiles (4x4 & 8x8).
  class CabacDecoder
    private CBF_OFF   = StaticArray[85, 89, 93, 97, 101, 0]
    private SIG_OFF   = StaticArray[105, 120, 134, 149, 152, 402]
    private LAST_OFF  = StaticArray[166, 181, 195, 210, 213, 417]
    private LEVEL_OFF = StaticArray[227, 237, 247, 257, 266, 426]

    @br : BitReader
    @range : Int32 = 510
    @offset : Int32 = 0
    @state = StaticArray(UInt8, 460).new(0_u8)
    @mps = StaticArray(UInt8, 460).new(0_u8)

    def initialize(@br : BitReader, slice_type : Int32, cabac_init_idc : Int32, slice_qp : Int32)
      @br.byte_align
      init_engine!
      init_contexts!(slice_type, cabac_init_idc, slice_qp)
    end

    # Reinitializes the arithmetic decoding engine (used after an I_PCM macroblock).
    def reinit_engine! : Nil
      init_engine!
    end

    private def init_engine! : Nil
      @range = 510
      @offset = 0
      9.times { @offset = (@offset << 1) | read_bit_safe }
    end

    private def init_contexts!(slice_type : Int32, cabac_init_idc : Int32, slice_qp : Int32) : Nil
      qp = slice_qp.clamp(0, 51)
      m_ptr, n_ptr = if slice_type == SliceHeader::SLICE_I
                       {CabacTables::CTX_INIT_I_M.to_unsafe, CabacTables::CTX_INIT_I_N.to_unsafe}
                     else
                       case cabac_init_idc
                       when 0 then {CabacTables::CTX_INIT_PB0_M.to_unsafe, CabacTables::CTX_INIT_PB0_N.to_unsafe}
                       when 1 then {CabacTables::CTX_INIT_PB1_M.to_unsafe, CabacTables::CTX_INIT_PB1_N.to_unsafe}
                       else        {CabacTables::CTX_INIT_PB2_M.to_unsafe, CabacTables::CTX_INIT_PB2_N.to_unsafe}
                       end
                     end

      state_ptr = @state.to_unsafe
      mps_ptr = @mps.to_unsafe
      460.times do |i|
        pre = ((m_ptr[i].to_i32 * qp) >> 4) + n_ptr[i].to_i32
        pre = 1 if pre < 1
        pre = 126 if pre > 126
        if pre <= 63
          state_ptr[i] = (63 - pre).to_u8
          mps_ptr[i] = 0_u8
        else
          state_ptr[i] = (pre - 64).to_u8
          mps_ptr[i] = 1_u8
        end
      end
    end

    @[AlwaysInline]
    private def read_bit_safe : Int32
      @br.bits_left > 0 ? @br.read_bit : 0
    end

    @[AlwaysInline]
    private def renorm! : Nil
      while @range < 256
        @range <<= 1
        @offset = (@offset << 1) | read_bit_safe
      end
    end

    # Decodes one regular binary decision using context *ctx_idx* (H.264 §9.3.3.2.2).
    @[AlwaysInline]
    def decode_decision(ctx_idx : Int32) : Int32
      q_range = (@range >> 6) & 3
      st = @state.to_unsafe[ctx_idx].to_i32
      r_lps = CabacTables::RANGE_TAB_LPS.to_unsafe[(st << 2) | q_range].to_i32
      @range -= r_lps

      if @offset >= @range
        # LPS path
        mps = @mps.to_unsafe[ctx_idx].to_i32
        val = 1 - mps
        @offset -= @range
        @range = r_lps
        @mps.to_unsafe[ctx_idx] = val.to_u8 if st == 0
        @state.to_unsafe[ctx_idx] = CabacTables::TRANS_IDX_LPS.to_unsafe[st]
      else
        # MPS path
        val = @mps.to_unsafe[ctx_idx].to_i32
        @state.to_unsafe[ctx_idx] = (st < 62 ? st + 1 : st).to_u8
      end

      renorm!
      val
    end

    # Decodes one equiprobable bypass bin (H.264 §9.3.3.2.3).
    @[AlwaysInline]
    def decode_bypass : Int32
      @offset = (@offset << 1) | read_bit_safe
      if @offset >= @range
        @offset -= @range
        1
      else
        0
      end
    end

    # Decodes the terminating bin (`end_of_slice_flag` or `I_PCM`, H.264 §9.3.3.2.4).
    @[AlwaysInline]
    def decode_terminate : Int32
      @range -= 2
      if @offset >= @range
        1
      else
        renorm!
        0
      end
    end

    # --- Syntax Element Decoders ---

    @[AlwaysInline]
    def decode_mb_skip_flag(is_b : Bool, cond_a : Int32, cond_b : Int32) : Bool
      base = is_b ? 24 : 11
      decode_decision(base + cond_a + cond_b) != 0
    end

    @[AlwaysInline]
    def decode_transform_size_8x8_flag(cond_a : Int32, cond_b : Int32) : Bool
      decode_decision(399 + cond_a + cond_b) != 0
    end

    # Decodes `mb_type` in an I-slice (returns 0..25).
    def decode_mb_type_i(cond_a : Int32, cond_b : Int32) : Int32
      return 0 if decode_decision(3 + cond_a + cond_b) == 0
      return 25 if decode_terminate == 1
      cbp_luma = decode_decision(6)
      cbp_c0 = decode_decision(7)
      cbp_chroma = cbp_c0 == 0 ? 0 : (1 + decode_decision(8))
      pred_mode = (decode_decision(9) << 1) | decode_decision(10)
      1 + cbp_luma * 12 + cbp_chroma * 4 + pred_mode
    end

    # Decodes `mb_type` in a P-slice (0..3 for P, 5..30 for Intra).
    def decode_mb_type_p : Int32
      if decode_decision(14) == 0
        # Inter P
        if decode_decision(15) == 0
          decode_decision(16) == 0 ? 0 : 3
        else
          decode_decision(17) == 0 ? 2 : 1
        end
      else
        # Intra suffix in P-slice (ctxIdxOffset = 17)
        5 + decode_intra_suffix(17)
      end
    end

    # Decodes `mb_type` in a B-slice (0..22 for B, 23..48 for Intra).
    def decode_mb_type_b(cond_a : Int32, cond_b : Int32) : Int32
      return 0 if decode_decision(27 + cond_a + cond_b) == 0
      if decode_decision(30) == 0
        return 1 + decode_decision(32)
      end
      if decode_decision(31) == 0
        v = (decode_decision(32) << 2) | (decode_decision(32) << 1) | decode_decision(32)
        return 3 + v
      end
      if decode_decision(32) == 0
        v = (decode_decision(32) << 2) | (decode_decision(32) << 1) | decode_decision(32)
        return 12 + v
      end
      if decode_decision(32) == 0
        if decode_decision(32) == 0
          return 20 + decode_decision(32)
        else
          # Intra suffix in B-slice (ctxIdxOffset = 32)
          return 23 + decode_intra_suffix(32)
        end
      end
      decode_decision(32) == 0 ? 11 : 22
    end

    private def decode_intra_suffix(base : Int32) : Int32
      return 0 if decode_decision(base) == 0
      return 25 if decode_terminate == 1
      cbp_luma = decode_decision(base + 1)
      cbp_c0 = decode_decision(base + 2)
      cbp_chroma = cbp_c0 == 0 ? 0 : (1 + decode_decision(base + 2))
      pred_mode = (decode_decision(base + 3) << 1) | decode_decision(base + 3)
      1 + cbp_luma * 12 + cbp_chroma * 4 + pred_mode
    end

    # Decodes `sub_mb_type` in a P-slice (0..3).
    def decode_sub_mb_type_p : Int32
      return 0 if decode_decision(21) == 1
      return 1 if decode_decision(22) == 0
      decode_decision(23) == 1 ? 2 : 3
    end

    # Decodes `sub_mb_type` in a B-slice (0..12).
    def decode_sub_mb_type_b : Int32
      return 0 if decode_decision(36) == 0
      if decode_decision(37) == 0
        return 1 + decode_decision(39)
      end
      if decode_decision(38) == 0
        return 3 + (decode_decision(39) << 1) + decode_decision(39)
      end
      if decode_decision(39) == 0
        return 7 + (decode_decision(39) << 1) + decode_decision(39)
      end
      11 + decode_decision(39)
    end

    # Decodes `prev_intra4x4_pred_mode_flag` / `prev_intra8x8_pred_mode_flag`.
    @[AlwaysInline]
    def decode_prev_intra_pred_mode_flag : Bool
      decode_decision(68) != 0
    end

    # Decodes `rem_intra4x4_pred_mode` / `rem_intra8x8_pred_mode` (3-bit FL, LSB first!).
    @[AlwaysInline]
    def decode_rem_intra_pred_mode : Int32
      b0 = decode_decision(69)
      b1 = decode_decision(69)
      b2 = decode_decision(69)
      b0 | (b1 << 1) | (b2 << 2)
    end

    # Decodes `intra_chroma_pred_mode` (0..3).
    def decode_intra_chroma_pred_mode(cond_a : Int32, cond_b : Int32) : Int32
      return 0 if decode_decision(64 + cond_a + cond_b) == 0
      return 1 if decode_decision(67) == 0
      return 2 if decode_decision(67) == 0
      3
    end

    # Decodes `ref_idx_l0` / `ref_idx_l1`.
    def decode_ref_idx(cond_a : Int32, cond_b : Int32) : Int32
      return 0 if decode_decision(54 + cond_a + (cond_b << 1)) == 0
      return 1 if decode_decision(58) == 0
      idx = 2
      while decode_decision(59) == 1
        idx += 1
      end
      idx
    end

    # Decodes one MVD component (`is_y`: false=x, true=y).
    def decode_mvd(is_y : Bool, abs_mvd_sum : Int32) : Int32
      base = is_y ? 47 : 40
      inc0 = abs_mvd_sum < 3 ? 0 : (abs_mvd_sum > 32 ? 2 : 1)
      return 0 if decode_decision(base + inc0) == 0

      mag = 1
      while mag < 9
        ctx_inc = mag < 4 ? (mag + 2) : 6
        break if decode_decision(base + ctx_inc) == 0
        mag += 1
      end

      if mag == 9
        k = 3
        while decode_bypass == 1
          mag += (1 << k)
          k += 1
        end
        suffix = 0
        k.times { suffix = (suffix << 1) | decode_bypass }
        mag += suffix
      end

      decode_bypass == 1 ? -mag : mag
    end

    # Decodes `coded_block_pattern` luma (4 bits) using neighbor 8x8 CBP bits.
    # `left_cbp` and `top_cbp` are the 4-bit luma CBP of left/top MBs (or -1 if unavailable).
    def decode_cbp_luma(left_cbp : Int32, top_cbp : Int32) : Int32
      cbp = 0
      # Sub-block 0 (TL): left = left_mb bit 1, top = top_mb bit 2
      ca = (left_cbp >= 0 && ((left_cbp >> 1) & 1) == 0) ? 1 : 0
      cb = (top_cbp >= 0 && ((top_cbp >> 2) & 1) == 0) ? 1 : 0
      cbp |= decode_decision(73 + ca + (cb << 1))

      # Sub-block 1 (TR): left = cur bit 0, top = top_mb bit 3
      ca = (cbp & 1) == 0 ? 1 : 0
      cb = (top_cbp >= 0 && ((top_cbp >> 3) & 1) == 0) ? 1 : 0
      cbp |= (decode_decision(73 + ca + (cb << 1)) << 1)

      # Sub-block 2 (BL): left = left_mb bit 3, top = cur bit 0
      ca = (left_cbp >= 0 && ((left_cbp >> 3) & 1) == 0) ? 1 : 0
      cb = (cbp & 1) == 0 ? 1 : 0
      cbp |= (decode_decision(73 + ca + (cb << 1)) << 2)

      # Sub-block 3 (BR): left = cur bit 2, top = cur bit 1
      ca = ((cbp >> 2) & 1) == 0 ? 1 : 0
      cb = ((cbp >> 1) & 1) == 0 ? 1 : 0
      cbp |= (decode_decision(73 + ca + (cb << 1)) << 3)

      cbp
    end

    # Decodes `coded_block_pattern` chroma (0, 1, or 2).
    # `left_cbp_c` and `top_cbp_c` are neighbor chroma CBP (0..2, or -1 if unavailable).
    def decode_cbp_chroma(left_cbp_c : Int32, top_cbp_c : Int32) : Int32
      ca0 = left_cbp_c > 0 ? 1 : 0
      cb0 = top_cbp_c > 0 ? 1 : 0
      return 0 if decode_decision(77 + ca0 + (cb0 << 1)) == 0
      ca1 = left_cbp_c == 2 ? 1 : 0
      cb1 = top_cbp_c == 2 ? 1 : 0
      1 + decode_decision(81 + ca1 + (cb1 << 1))
    end

    # Decodes `mb_qp_delta`.
    def decode_mb_qp_delta(prev_nonzero : Bool) : Int32
      return 0 if decode_decision(prev_nonzero ? 61 : 60) == 0
      code = 1
      if decode_decision(62) == 1
        code = 2
        while decode_decision(63) == 1
          code += 1
        end
      end
      (code & 1) != 0 ? ((code + 1) >> 1) : -(code >> 1)
    end

    # Decodes a CABAC residual block into *coeffs* (raster order).
    # *cat*: 0=LumaDC, 1=LumaAC, 2=Luma4x4, 3=ChromaDC, 4=ChromaAC, 5=Luma8x8.
    # Returns the number of non-zero coefficients decoded.
    def decode_residual_block(
      coeffs : Pointer(Int32),
      cat : Int32,
      max_num : Int32,
      start_idx : Int32,
      cbf_ctx_inc : Int32,
      zigzag : Bool = true,
    ) : Int32
      if cat < 5
        return 0 if decode_decision(CBF_OFF.to_unsafe[cat] + cbf_ctx_inc) == 0
      end

      sig_off = SIG_OFF.to_unsafe[cat]
      last_off = LAST_OFF.to_unsafe[cat]
      sig_list = uninitialized Int32[64]
      num_sig = 0

      i = 0
      last_idx = max_num - 1
      while i < last_idx
        sig_ctx = cat == 5 ? (sig_off + CabacTables::SIG_COEFF_8X8_FRAME.to_unsafe[i].to_i32) : (sig_off + i)
        if decode_decision(sig_ctx) == 1
          sig_list[num_sig] = i
          num_sig += 1
          last_ctx = cat == 5 ? (last_off + CabacTables::LAST_SIG_COEFF_8X8.to_unsafe[i].to_i32) : (last_off + i)
          break if decode_decision(last_ctx) == 1
        end
        i += 1
      end
      if i == last_idx
        sig_list[num_sig] = last_idx
        num_sig += 1
      end

      level_off = LEVEL_OFF.to_unsafe[cat]
      max_bin1_inc = cat == 3 ? 3 : 4
      num_eq1 = 0
      num_gt1 = 0

      k = num_sig - 1
      while k >= 0
        inc0 = num_gt1 != 0 ? 0 : (num_eq1 < 3 ? (1 + num_eq1) : 4)
        abs_level = if decode_decision(level_off + inc0) == 0
                      num_eq1 += 1
                      1
                    else
                      inc1 = 5 + (num_gt1 < max_bin1_inc ? num_gt1 : max_bin1_inc)
                      ctx_bin1 = level_off + inc1
                      abs_m1 = 1
                      while abs_m1 < 14 && decode_decision(ctx_bin1) == 1
                        abs_m1 += 1
                      end
                      if abs_m1 == 14
                        eg_k = 0
                        while decode_bypass == 1
                          abs_m1 += (1 << eg_k)
                          eg_k += 1
                        end
                        suffix = 0
                        eg_k.times { suffix = (suffix << 1) | decode_bypass }
                        abs_m1 += suffix
                      end
                      num_gt1 += 1
                      abs_m1 + 1
                    end

        level = decode_bypass == 1 ? -abs_level : abs_level
        scan_pos = start_idx + sig_list[k]
        if cat == 5
          coeffs[Transform::ZIGZAG_8X8.to_unsafe[scan_pos]] = level
        elsif zigzag
          coeffs[Transform::ZIGZAG_4X4.to_unsafe[scan_pos]] = level
        else
          coeffs[scan_pos] = level
        end
        k -= 1
      end

      num_sig
    end
  end
end
