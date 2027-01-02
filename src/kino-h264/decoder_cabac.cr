module Kino::H264
  class Decoder
    private def decode_slice_cabac(br : BitReader, header : SliceHeader) : Int32
      cabac = CabacDecoder.new(br, header.slice_type, header.cabac_init_idc, header.slice_qp)
      @prev_mb_qp_delta_nonzero = false
      total_mbs = @mb_w * @mb_h
      mb_idx = header.first_mb_in_slice

      while mb_idx < total_mbs
        mark_mb_slice_meta(mb_idx)
        mb_x = mb_idx % @mb_w
        mb_y = mb_idx // @mb_w

        if header.i_slice?
          mb_type = cabac.decode_mb_type_i(cabac_mb_type_i_cond(mb_x - 1, mb_y), cabac_mb_type_i_cond(mb_x, mb_y - 1))
          decode_intra_mb_cabac(cabac, br, mb_idx, mb_type)
        elsif header.p_slice?
          skip = cabac.decode_mb_skip_flag(false, cabac_skip_cond(mb_x - 1, mb_y), cabac_skip_cond(mb_x, mb_y - 1))
          if skip
            @mb_skip[mb_idx] = true
            @mb_type_raw[mb_idx] = -1
            @mb_cbp_luma[mb_idx] = 0
            @mb_cbp_chroma[mb_idx] = 0
            @prev_mb_qp_delta_nonzero = false
            clear_mb_mvd(mb_x, mb_y)
            clear_mb_cbf_dc(mb_idx)
            decode_p_skip_mb(mb_idx)
          else
            mb_type = cabac.decode_mb_type_p
            if mb_type >= 5
              decode_intra_mb_cabac(cabac, br, mb_idx, mb_type - 5)
            else
              decode_p_inter_mb_cabac(cabac, mb_idx, mb_type)
            end
          end
        else # B-slice
          skip = cabac.decode_mb_skip_flag(true, cabac_skip_cond(mb_x - 1, mb_y), cabac_skip_cond(mb_x, mb_y - 1))
          if skip
            @mb_skip[mb_idx] = true
            @mb_type_raw[mb_idx] = -1
            @mb_cbp_luma[mb_idx] = 0
            @mb_cbp_chroma[mb_idx] = 0
            @prev_mb_qp_delta_nonzero = false
            clear_mb_mvd(mb_x, mb_y)
            clear_mb_cbf_dc(mb_idx)
            decode_b_skip_mb(mb_idx)
          else
            mb_type = cabac.decode_mb_type_b(cabac_mb_type_b_cond(mb_x - 1, mb_y), cabac_mb_type_b_cond(mb_x, mb_y - 1))
            if mb_type >= 23
              decode_intra_mb_cabac(cabac, br, mb_idx, mb_type - 23)
            else
              decode_b_inter_mb_cabac(cabac, mb_idx, mb_type)
            end
          end
        end

        mb_idx += 1
        break if cabac.decode_terminate == 1
      end

      mb_idx
    end

    # --- CABAC Neighbor Context Helpers ---

    @[AlwaysInline]
    private def mb_in_cur_slice?(mx : Int32, my : Int32) : Bool
      mx >= 0 && my >= 0 && mx < @mb_w && my < @mb_h && @mb_slice_id[my * @mb_w + mx] == @cur_slice_id
    end

    @[AlwaysInline]
    private def cabac_skip_cond(mx : Int32, my : Int32) : Int32
      return 0 unless mb_in_cur_slice?(mx, my)
      @mb_skip[my * @mb_w + mx] ? 0 : 1
    end

    @[AlwaysInline]
    private def cabac_mb_type_i_cond(mx : Int32, my : Int32) : Int32
      return 0 unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      (@mb_i16x16[idx] || @mb_ipcm[idx]) ? 1 : 0
    end

    @[AlwaysInline]
    private def cabac_mb_type_b_cond(mx : Int32, my : Int32) : Int32
      return 0 unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      return 0 if @mb_skip[idx]
      (@mb_type_raw[idx] == 0 && !@mb_intra[idx]) ? 0 : 1
    end

    @[AlwaysInline]
    private def cabac_t8x8_cond(mx : Int32, my : Int32) : Int32
      return 0 unless mb_in_cur_slice?(mx, my)
      @mb_transform_8x8[my * @mb_w + mx] ? 1 : 0
    end

    @[AlwaysInline]
    private def cabac_intra_chroma_cond(mx : Int32, my : Int32) : Int32
      return 0 unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      (@mb_intra[idx] && !@mb_ipcm[idx] && @mb_intra_chroma_mode[idx] != 0) ? 1 : 0
    end

    private def cabac_ref_idx_cond(list_idx : Int32, nx4 : Int32, ny4 : Int32) : Int32
      return 0 if nx4 < 0 || ny4 < 0
      n_mb = (ny4 >> 2) * @mb_w + (nx4 >> 2)
      return 0 unless @mb_slice_id[n_mb] == @cur_slice_id
      return 0 if @mb_intra[n_mb] || @mb_skip[n_mb]
      idx = ny4 * (@mb_w * 4) + nx4
      return 0 if @blk_direct[idx]
      ridx = list_idx == 0 ? @ref_idx[idx].to_i32 : @ref_idx_l1[idx].to_i32
      ridx > 0 ? 1 : 0
    end

    private def cabac_abs_mvd(list_idx : Int32, is_y : Bool, nx4 : Int32, ny4 : Int32) : Int32
      return 0 if nx4 < 0 || ny4 < 0
      n_mb = (ny4 >> 2) * @mb_w + (nx4 >> 2)
      return 0 unless @mb_slice_id[n_mb] == @cur_slice_id
      return 0 if @mb_intra[n_mb] || @mb_skip[n_mb]
      idx = ny4 * (@mb_w * 4) + nx4
      return 0 if @blk_direct[idx]
      if list_idx == 0
        (is_y ? @mvd_l0_y[idx] : @mvd_l0_x[idx]).to_i32.abs
      else
        (is_y ? @mvd_l1_y[idx] : @mvd_l1_x[idx]).to_i32.abs
      end
    end

    private def cabac_neighbor_cbp_luma(mx : Int32, my : Int32) : Int32
      return -1 unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      return 15 if @mb_ipcm[idx]
      @mb_cbp_luma[idx]
    end

    private def cabac_neighbor_cbp_chroma(mx : Int32, my : Int32) : Int32
      return -1 unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      return 2 if @mb_ipcm[idx]
      @mb_cbp_chroma[idx]
    end

    # CBF context increment (H.264 §9.3.3.1.1.9):
    # `cat`: 0=LumaDC, 1=LumaAC, 2=Luma4x4, 3=ChromaDC, 4=ChromaAC.
    private def cabac_cbf_ctx_luma_dc(mb_x : Int32, mb_y : Int32) : Int32
      ca = cabac_cbf_dc_neighbor(mb_x - 1, mb_y, 0, cur_intra: true)
      cb = cabac_cbf_dc_neighbor(mb_x, mb_y - 1, 0, cur_intra: true)
      ca + (cb << 1)
    end

    private def cabac_cbf_ctx_chroma_dc(mb_x : Int32, mb_y : Int32, plane : Int32, cur_intra : Bool) : Int32
      ca = cabac_cbf_dc_neighbor(mb_x - 1, mb_y, plane, cur_intra: cur_intra)
      cb = cabac_cbf_dc_neighbor(mb_x, mb_y - 1, plane, cur_intra: cur_intra)
      ca + (cb << 1)
    end

    private def cabac_cbf_dc_neighbor(mx : Int32, my : Int32, kind : Int32, *, cur_intra : Bool) : Int32
      return (cur_intra ? 1 : 0) unless mb_in_cur_slice?(mx, my)
      idx = my * @mb_w + mx
      return 1 if @mb_ipcm[idx]
      case kind
      when 0 # Luma DC: only I_16x16 neighbors have Luma DC
        return 0 unless @mb_i16x16[idx]
        @cbf_luma_dc[idx].to_i32
      when 1 # Cb DC
        @cbf_cb_dc[idx].to_i32
      else # Cr DC
        @cbf_cr_dc[idx].to_i32
      end
    end

    private def cabac_cbf_ctx_luma_4x4(x4 : Int32, y4 : Int32, cur_intra : Bool) : Int32
      ca = cabac_cbf_y_neighbor(x4 - 1, y4, cur_intra)
      cb = cabac_cbf_y_neighbor(x4, y4 - 1, cur_intra)
      ca + (cb << 1)
    end

    private def cabac_cbf_y_neighbor(nx4 : Int32, ny4 : Int32, cur_intra : Bool) : Int32
      return (cur_intra ? 1 : 0) if nx4 < 0 || ny4 < 0
      n_mb = (ny4 >> 2) * @mb_w + (nx4 >> 2)
      return (cur_intra ? 1 : 0) unless @mb_slice_id[n_mb] == @cur_slice_id
      return 1 if @mb_ipcm[n_mb]
      @nnz_y.to_unsafe[ny4 * (@mb_w * 4) + nx4] > 0_u8 ? 1 : 0
    end

    private def cabac_cbf_ctx_chroma_ac(nnz : Slice(UInt8), x2 : Int32, y2 : Int32, cur_intra : Bool) : Int32
      ca = cabac_cbf_c_neighbor(nnz, x2 - 1, y2, cur_intra)
      cb = cabac_cbf_c_neighbor(nnz, x2, y2 - 1, cur_intra)
      ca + (cb << 1)
    end

    private def cabac_cbf_c_neighbor(nnz : Slice(UInt8), nx2 : Int32, ny2 : Int32, cur_intra : Bool) : Int32
      return (cur_intra ? 1 : 0) if nx2 < 0 || ny2 < 0
      n_mb = (ny2 >> 1) * @mb_w + (nx2 >> 1)
      return (cur_intra ? 1 : 0) unless @mb_slice_id[n_mb] == @cur_slice_id
      return 1 if @mb_ipcm[n_mb]
      nnz.to_unsafe[ny2 * (@mb_w * 2) + nx2] > 0_u8 ? 1 : 0
    end

    private def clear_mb_mvd(mb_x : Int32, mb_y : Int32) : Nil
      set_block_mvd(0, mb_x * 4, mb_y * 4, 4, 4, 0_i16, 0_i16)
      set_block_mvd(1, mb_x * 4, mb_y * 4, 4, 4, 0_i16, 0_i16)
    end

    private def set_block_mvd(list_idx : Int32, x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, mx : Int16, my : Int16) : Nil
      w_all = @mb_w * 4
      if list_idx == 0
        h4.times do |r|
          off = (y4 + r) * w_all + x4
          w4.times do |c|
            @mvd_l0_x[off + c] = mx
            @mvd_l0_y[off + c] = my
          end
        end
      else
        h4.times do |r|
          off = (y4 + r) * w_all + x4
          w4.times do |c|
            @mvd_l1_x[off + c] = mx
            @mvd_l1_y[off + c] = my
          end
        end
      end
    end

    private def clear_mb_cbf_dc(mb_idx : Int32) : Nil
      @cbf_luma_dc[mb_idx] = 0_u8
      @cbf_cb_dc[mb_idx] = 0_u8
      @cbf_cr_dc[mb_idx] = 0_u8
    end

    private def update_qp_cabac(cabac : CabacDecoder) : Nil
      delta = cabac.decode_mb_qp_delta(@prev_mb_qp_delta_nonzero)
      @prev_mb_qp_delta_nonzero = delta != 0
      @cur_qp = (@cur_qp + delta + 52) % 52
    end

    # --- CABAC Intra Macroblocks ---

    private def decode_intra_mb_cabac(cabac : CabacDecoder, br : BitReader, mb_idx : Int32, mb_type : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = true
      @mb_skip[mb_idx] = false
      @mb_type_raw[mb_idx] = mb_type
      set_block_inter_state_dual(mb_x * 4, mb_y * 4, 4, 4, -1_i8, -1, 0, 0_i16, 0_i16, -1_i8, -1, 0, 0_i16, 0_i16)
      clear_mb_mvd(mb_x, mb_y)

      if mb_type == 0
        @mb_i16x16[mb_idx] = false
        @mb_ipcm[mb_idx] = false
        t8x8 = @cur_transform_8x8_mode ? cabac.decode_transform_size_8x8_flag(cabac_t8x8_cond(mb_x - 1, mb_y), cabac_t8x8_cond(mb_x, mb_y - 1)) : false
        @mb_transform_8x8[mb_idx] = t8x8
        if t8x8
          decode_i8x8_mb_cabac(cabac, mb_idx, mb_x, mb_y)
        else
          decode_i4x4_mb_cabac(cabac, mb_idx, mb_x, mb_y)
        end
      elsif mb_type <= 24
        @mb_i16x16[mb_idx] = true
        @mb_ipcm[mb_idx] = false
        @mb_transform_8x8[mb_idx] = false
        decode_i16x16_mb_cabac(cabac, mb_idx, mb_x, mb_y, mb_type)
      elsif mb_type == 25
        @mb_i16x16[mb_idx] = false
        @mb_ipcm[mb_idx] = true
        @mb_transform_8x8[mb_idx] = false
        @mb_cbp_luma[mb_idx] = 15
        @mb_cbp_chroma[mb_idx] = 2
        @cbf_luma_dc[mb_idx] = 1_u8
        @cbf_cb_dc[mb_idx] = 1_u8
        @cbf_cr_dc[mb_idx] = 1_u8
        @prev_mb_qp_delta_nonzero = false
        decode_ipcm_mb(br, mb_x, mb_y)
        cabac.reinit_engine!
      else
        raise Error.new("Invalid CABAC Intra mb_type #{mb_type}")
      end
      @mb_qp[mb_idx] = @cur_qp
    end

    private def decode_i4x4_mb_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32) : Nil
      modes = StaticArray(Int32, 16).new(2)
      16.times do |blk_idx|
        x4 = mb_x * 4 + BLOCK_X4[blk_idx]
        y4 = mb_y * 4 + BLOCK_Y4[blk_idx]
        mpm = predict_intra4x4_mode(x4, y4)
        mode = if cabac.decode_prev_intra_pred_mode_flag
                 mpm
               else
                 rem = cabac.decode_rem_intra_pred_mode
                 rem < mpm ? rem : rem + 1
               end
        modes[blk_idx] = mode
        @intra4x4_modes[y4 * (@mb_w * 4) + x4] = mode.to_u8
      end

      chroma_mode = cabac.decode_intra_chroma_pred_mode(cabac_intra_chroma_cond(mb_x - 1, mb_y), cabac_intra_chroma_cond(mb_x, mb_y - 1))
      @mb_intra_chroma_mode[mb_idx] = chroma_mode.to_u8

      cbp_luma = cabac.decode_cbp_luma(cabac_neighbor_cbp_luma(mb_x - 1, mb_y), cabac_neighbor_cbp_luma(mb_x, mb_y - 1))
      cbp_chroma = cabac.decode_cbp_chroma(cabac_neighbor_cbp_chroma(mb_x - 1, mb_y), cabac_neighbor_cbp_chroma(mb_x, mb_y - 1))
      @mb_cbp_luma[mb_idx] = cbp_luma
      @mb_cbp_chroma[mb_idx] = cbp_chroma
      @cbf_luma_dc[mb_idx] = 0_u8

      if cbp_luma > 0 || cbp_chroma > 0
        update_qp_cabac(cabac)
      else
        @prev_mb_qp_delta_nonzero = false
      end

      reconstruct_i4x4_luma_cabac(cabac, mb_x, mb_y, modes, cbp_luma)
      reconstruct_intra_chroma_cabac(cabac, mb_idx, mb_x, mb_y, chroma_mode, cbp_chroma)
    end

    private def reconstruct_i4x4_luma_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, modes : StaticArray(Int32, 16), cbp_luma : Int32) : Nil
      avail_mb_top = intra_mb_avail?(mb_x, mb_y - 1)
      avail_mb_left = intra_mb_avail?(mb_x - 1, mb_y)
      avail_mb_tr = intra_mb_avail?(mb_x + 1, mb_y - 1)

      pred4 = StaticArray(UInt8, 16).new(0_u8)
      coeffs = StaticArray(Int32, 16).new(0)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16

      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4

        IntraPred.predict_4x4(
          @cur_y.to_unsafe, @stride_y, px, py, modes[blk_idx], pred4.to_unsafe,
          avail_top: by4 > 0 || avail_mb_top,
          avail_left: bx4 > 0 || avail_mb_left,
          avail_tr: i4x4_tr_avail?(blk_idx, bx4, by4, avail_mb_top, avail_mb_tr),
        )

        if (cbp_luma & (1 << (blk_idx >> 2))) != 0
          coeffs.to_unsafe.clear(16)
          cbf_inc = cabac_cbf_ctx_luma_4x4(x4, y4, true)
          tc = cabac.decode_residual_block(coeffs.to_unsafe, 2, 16, 0, cbf_inc)
          set_nnz_y(x4, y4, tc.to_u8)
          if tc > 0
            Transform.dequant_inverse_4x4(coeffs.to_unsafe, res.to_unsafe, @cur_qp, scaling_list: active_scaling_4x4(0))
            add_res_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4, res.to_unsafe)
          else
            copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4)
          end
        else
          set_nnz_y(x4, y4, 0_u8)
          copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4)
        end
      end
    end

    private def decode_i8x8_mb_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32) : Nil
      modes = StaticArray(Int32, 4).new(2)
      w4 = @mb_w * 4
      4.times do |blk8|
        bx4 = SUB_MB_X4[blk8]
        by4 = SUB_MB_Y4[blk8]
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4
        mpm = predict_intra4x4_mode(x4, y4)
        mode = if cabac.decode_prev_intra_pred_mode_flag
                 mpm
               else
                 rem = cabac.decode_rem_intra_pred_mode
                 rem < mpm ? rem : rem + 1
               end
        modes[blk8] = mode
        2.times do |r|
          2.times { |c| @intra4x4_modes[(y4 + r) * w4 + x4 + c] = mode.to_u8 }
        end
      end

      chroma_mode = cabac.decode_intra_chroma_pred_mode(cabac_intra_chroma_cond(mb_x - 1, mb_y), cabac_intra_chroma_cond(mb_x, mb_y - 1))
      @mb_intra_chroma_mode[mb_idx] = chroma_mode.to_u8

      cbp_luma = cabac.decode_cbp_luma(cabac_neighbor_cbp_luma(mb_x - 1, mb_y), cabac_neighbor_cbp_luma(mb_x, mb_y - 1))
      cbp_chroma = cabac.decode_cbp_chroma(cabac_neighbor_cbp_chroma(mb_x - 1, mb_y), cabac_neighbor_cbp_chroma(mb_x, mb_y - 1))
      @mb_cbp_luma[mb_idx] = cbp_luma
      @mb_cbp_chroma[mb_idx] = cbp_chroma
      @cbf_luma_dc[mb_idx] = 0_u8

      if cbp_luma > 0 || cbp_chroma > 0
        update_qp_cabac(cabac)
      else
        @prev_mb_qp_delta_nonzero = false
      end

      avail_mb_top = intra_mb_avail?(mb_x, mb_y - 1)
      avail_mb_left = intra_mb_avail?(mb_x - 1, mb_y)
      avail_mb_tl = intra_mb_avail?(mb_x - 1, mb_y - 1)
      avail_mb_tr = intra_mb_avail?(mb_x + 1, mb_y - 1)

      pred8 = StaticArray(UInt8, 64).new(0_u8)
      coeffs8 = StaticArray(Int32, 64).new(0)
      res8 = StaticArray(Int32, 64).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16

      4.times do |blk8|
        bx4 = SUB_MB_X4[blk8]
        by4 = SUB_MB_Y4[blk8]
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4

        avail_top = by4 > 0 || avail_mb_top
        avail_left = bx4 > 0 || avail_mb_left
        avail_tl = case blk8
                   when 0 then avail_mb_tl
                   when 1 then avail_mb_top
                   when 2 then avail_mb_left
                   else        true
                   end
        avail_tr = case blk8
                   when 0 then avail_mb_top
                   when 1 then avail_mb_tr
                   when 2 then true
                   else        false
                   end

        IntraPred.predict_8x8(
          @cur_y.to_unsafe, @stride_y, px, py, modes[blk8], pred8.to_unsafe,
          avail_top: avail_top, avail_left: avail_left, avail_tl: avail_tl, avail_tr: avail_tr,
        )

        if (cbp_luma & (1 << blk8)) != 0
          coeffs8.to_unsafe.clear(64)
          tc = cabac.decode_residual_block(coeffs8.to_unsafe, 5, 64, 0, 0)
          nnz_val = tc > 0 ? 1_u8 : 0_u8
          2.times { |r| 2.times { |c| set_nnz_y(x4 + c, y4 + r, nnz_val) } }
          if tc > 0
            Transform.dequant_inverse_8x8(coeffs8.to_unsafe, res8.to_unsafe, @cur_qp, scaling_list: active_scaling_8x8(0))
            add_res_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred8.to_unsafe, 8, res8.to_unsafe)
          else
            copy_pred_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred8.to_unsafe, 8)
          end
        else
          2.times { |r| 2.times { |c| set_nnz_y(x4 + c, y4 + r, 0_u8) } }
          copy_pred_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred8.to_unsafe, 8)
        end
      end

      reconstruct_intra_chroma_cabac(cabac, mb_idx, mb_x, mb_y, chroma_mode, cbp_chroma)
    end

    private def decode_i16x16_mb_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32, mb_type : Int32) : Nil
      set_mb_intra4x4_dc(mb_x, mb_y)
      idx = mb_type - 1
      cbp_luma = idx >= 12 ? 15 : 0
      rem = idx >= 12 ? (idx - 12) : idx
      cbp_chroma = rem >> 2
      pred_mode = rem & 3
      @mb_cbp_luma[mb_idx] = cbp_luma
      @mb_cbp_chroma[mb_idx] = cbp_chroma

      chroma_mode = cabac.decode_intra_chroma_pred_mode(cabac_intra_chroma_cond(mb_x - 1, mb_y), cabac_intra_chroma_cond(mb_x, mb_y - 1))
      @mb_intra_chroma_mode[mb_idx] = chroma_mode.to_u8
      update_qp_cabac(cabac)

      @luma_dc.to_unsafe.clear(16)
      dc_tc = cabac.decode_residual_block(@luma_dc.to_unsafe, 0, 16, 0, cabac_cbf_ctx_luma_dc(mb_x, mb_y))
      @cbf_luma_dc[mb_idx] = dc_tc > 0 ? 1_u8 : 0_u8

      @luma_blocks.to_unsafe.clear(256)
      if cbp_luma != 0
        16.times do |blk_idx|
          x4 = mb_x * 4 + BLOCK_X4[blk_idx]
          y4 = mb_y * 4 + BLOCK_Y4[blk_idx]
          blk = @luma_blocks.to_unsafe + blk_idx * 16
          tc = cabac.decode_residual_block(blk, 1, 15, 1, cabac_cbf_ctx_luma_4x4(x4, y4, true))
          set_nnz_y(x4, y4, tc.to_u8)
        end
      else
        clear_mb_nnz_y(mb_x, mb_y)
      end

      IntraPred.predict_16x16(
        @cur_y.to_unsafe, @stride_y, mb_x * 16, mb_y * 16, pred_mode, @pred_y.to_unsafe,
        avail_top: intra_mb_avail?(mb_x, mb_y - 1),
        avail_left: intra_mb_avail?(mb_x - 1, mb_y),
      )

      recon_dc = StaticArray(Int32, 16).new(0)
      sl = active_scaling_4x4(0)
      Transform.inverse_hadamard_4x4_dequant(@luma_dc.to_unsafe, recon_dc.to_unsafe, @cur_qp, scale0: sl ? sl[0] : 16)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16
      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        blk = @luma_blocks.to_unsafe + blk_idx * 16
        Transform.dequant_inverse_4x4(blk, res.to_unsafe, @cur_qp, dc_override: recon_dc[by4 * 4 + bx4], scaling_list: sl)
        add_res_4x4(@cur_y.to_unsafe, @stride_y, x0 + bx4 * 4, y0 + by4 * 4, @pred_y.to_unsafe + by4 * 4 * 16 + bx4 * 4, 16, res.to_unsafe)
      end

      reconstruct_intra_chroma_cabac(cabac, mb_idx, mb_x, mb_y, chroma_mode, cbp_chroma)
    end

    private def reconstruct_intra_chroma_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32, chroma_mode : Int32, cbp_chroma : Int32) : Nil
      avail_top = intra_mb_avail?(mb_x, mb_y - 1)
      avail_left = intra_mb_avail?(mb_x - 1, mb_y)
      cx0 = mb_x * 8
      cy0 = mb_y * 8
      IntraPred.predict_chroma(@cur_u.to_unsafe, @stride_c, cx0, cy0, chroma_mode, @pred_u.to_unsafe, avail_top: avail_top, avail_left: avail_left)
      IntraPred.predict_chroma(@cur_v.to_unsafe, @stride_c, cx0, cy0, chroma_mode, @pred_v.to_unsafe, avail_top: avail_top, avail_left: avail_left)
      decode_and_reconstruct_chroma_cabac(cabac, mb_idx, mb_x, mb_y, cbp_chroma, cur_intra: true)
    end

    # --- CABAC P-Slice Inter Macroblocks ---

    private def decode_p_inter_mb_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_type : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = false
      @mb_skip[mb_idx] = false
      @mb_i16x16[mb_idx] = false
      @mb_ipcm[mb_idx] = false
      @mb_type_raw[mb_idx] = mb_type
      set_mb_intra4x4_dc(mb_x, mb_y)
      set_block_mvd(1, mb_x * 4, mb_y * 4, 4, 4, 0_i16, 0_i16)

      no_sub_lt_8x8 = true
      case mb_type
      when 0 # P_L0_16x16
        decode_p_16x16_cabac(cabac, mb_x, mb_y)
      when 1 # P_L0_L0_16x8
        decode_p_16x8_cabac(cabac, mb_x, mb_y)
      when 2 # P_L0_L0_8x16
        decode_p_8x16_cabac(cabac, mb_x, mb_y)
      when 3 # P_8x8
        no_sub_lt_8x8 = decode_p_8x8_cabac(cabac, mb_x, mb_y)
      else
        raise Error.new("Invalid CABAC P mb_type #{mb_type}")
      end

      decode_inter_residual_cabac(cabac, mb_idx, mb_x, mb_y, no_sub_lt_8x8)
    end

    private def decode_p_16x16_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      r0 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0
      mvdx = cabac.decode_mvd(false, cabac_abs_mvd(0, false, x4 - 1, y4) + cabac_abs_mvd(0, false, x4, y4 - 1))
      mvdy = cabac.decode_mvd(true, cabac_abs_mvd(0, true, x4 - 1, y4) + cabac_abs_mvd(0, true, x4, y4 - 1))
      pmvx, pmvy = predict_mv_list(0, x4, y4, 4, 4, r0, 0)
      mvx = pmvx + mvdx; mvy = pmvy + mvdy
      ref = ref_frame_for_list(0, r0)
      set_block_inter_state_dual(x4, y4, 4, 4, r0.to_i8, ref.pic_id, ref.poc, mvx.to_i16, mvy.to_i16, -1_i8, -1, 0, 0_i16, 0_i16)
      set_block_mvd(0, x4, y4, 4, 4, mvdx.to_i16, mvdy.to_i16)
      mc_bipred_partition(mb_x * 16, mb_y * 16, 0, 0, 16, 16, r0, mvx, mvy, -1, 0, 0)
    end

    private def decode_p_16x8_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      r0 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0
      set_block_ref_only(0, x4, y4, 4, 2, r0.to_i8, false)
      r1 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4 + 2), cabac_ref_idx_cond(0, x4, y4 + 1)) : 0
      set_block_ref_only(0, x4, y4 + 2, 4, 2, r1.to_i8, false)

      apply_p_part_cabac(cabac, x4, y4, 4, 2, r0, 1, mb_x * 16, mb_y * 16, 0, 0)
      apply_p_part_cabac(cabac, x4, y4 + 2, 4, 2, r1, 2, mb_x * 16, mb_y * 16, 0, 8)
    end

    private def decode_p_8x16_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      r0 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0
      set_block_ref_only(0, x4, y4, 2, 4, r0.to_i8, false)
      r1 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 + 1, y4), cabac_ref_idx_cond(0, x4 + 2, y4 - 1)) : 0
      set_block_ref_only(0, x4 + 2, y4, 2, 4, r1.to_i8, false)

      apply_p_part_cabac(cabac, x4, y4, 2, 4, r0, 3, mb_x * 16, mb_y * 16, 0, 0)
      apply_p_part_cabac(cabac, x4 + 2, y4, 2, 4, r1, 4, mb_x * 16, mb_y * 16, 8, 0)
    end

    private def decode_p_8x8_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32) : Bool
      sub_types = StaticArray(Int32, 4).new { cabac.decode_sub_mb_type_p }
      ref_idxs = StaticArray(Int32, 4).new(0)
      no_sub_lt_8x8 = true
      4.times do |sub|
        no_sub_lt_8x8 = false if sub_types[sub] != 0
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        ridx = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, sx4 - 1, sy4), cabac_ref_idx_cond(0, sx4, sy4 - 1)) : 0
        ref_idxs[sub] = ridx
        set_block_ref_only(0, sx4, sy4, 2, 2, ridx.to_i8, false)
      end

      4.times do |sub|
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        lx = SUB_MB_X4[sub] * 4
        ly = SUB_MB_Y4[sub] * 4
        ridx = ref_idxs[sub]
        case sub_types[sub]
        when 0
          apply_p_part_cabac(cabac, sx4, sy4, 2, 2, ridx, 0, mb_x * 16, mb_y * 16, lx, ly)
        when 1
          apply_p_part_cabac(cabac, sx4, sy4, 2, 1, ridx, 0, mb_x * 16, mb_y * 16, lx, ly)
          apply_p_part_cabac(cabac, sx4, sy4 + 1, 2, 1, ridx, 0, mb_x * 16, mb_y * 16, lx, ly + 4)
        when 2
          apply_p_part_cabac(cabac, sx4, sy4, 1, 2, ridx, 0, mb_x * 16, mb_y * 16, lx, ly)
          apply_p_part_cabac(cabac, sx4 + 1, sy4, 1, 2, ridx, 0, mb_x * 16, mb_y * 16, lx + 4, ly)
        when 3
          4.times do |p|
            dx4 = p & 1; dy4 = p >> 1
            apply_p_part_cabac(cabac, sx4 + dx4, sy4 + dy4, 1, 1, ridx, 0, mb_x * 16, mb_y * 16, lx + dx4 * 4, ly + dy4 * 4)
          end
        end
      end
      no_sub_lt_8x8
    end

    private def apply_p_part_cabac(
      cabac : CabacDecoder,
      x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32,
      ridx : Int32, dir_mode : Int32,
      mb_px : Int32, mb_py : Int32, lx : Int32, ly : Int32,
    ) : Nil
      mvdx = cabac.decode_mvd(false, cabac_abs_mvd(0, false, x4 - 1, y4) + cabac_abs_mvd(0, false, x4, y4 - 1))
      mvdy = cabac.decode_mvd(true, cabac_abs_mvd(0, true, x4 - 1, y4) + cabac_abs_mvd(0, true, x4, y4 - 1))
      pmvx, pmvy = predict_mv_list(0, x4, y4, w4, h4, ridx, dir_mode)
      mvx = pmvx + mvdx; mvy = pmvy + mvdy
      ref = ref_frame_for_list(0, ridx)
      set_block_inter_state_dual(x4, y4, w4, h4, ridx.to_i8, ref.pic_id, ref.poc, mvx.to_i16, mvy.to_i16, -1_i8, -1, 0, 0_i16, 0_i16)
      set_block_mvd(0, x4, y4, w4, h4, mvdx.to_i16, mvdy.to_i16)
      mc_bipred_partition(mb_px, mb_py, lx, ly, w4 * 4, h4 * 4, ridx, mvx, mvy, -1, 0, 0)
    end

    # --- CABAC B-Slice Inter Macroblocks ---

    private def decode_b_skip_mb(mb_idx : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = false
      @mb_i16x16[mb_idx] = false
      @mb_ipcm[mb_idx] = false
      @mb_transform_8x8[mb_idx] = false
      @mb_qp[mb_idx] = @cur_qp
      set_mb_intra4x4_dc(mb_x, mb_y)
      derive_b_direct_16x16(mb_x, mb_y, direct_to_frame: true)
      clear_mb_nnz(mb_x, mb_y)
    end

    private def decode_b_inter_mb_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_type : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = false
      @mb_skip[mb_idx] = false
      @mb_i16x16[mb_idx] = false
      @mb_ipcm[mb_idx] = false
      @mb_type_raw[mb_idx] = mb_type
      set_mb_intra4x4_dc(mb_x, mb_y)

      shape, pred0, pred1 = B_MB_INFO[mb_type]
      no_sub_lt_8x8 = true
      case shape
      when 0 # B_Direct_16x16
        clear_mb_mvd(mb_x, mb_y)
        derive_b_direct_16x16(mb_x, mb_y, direct_to_frame: false)
        no_sub_lt_8x8 = @cur_direct_8x8_inference
      when 1 # 16x16
        decode_b_16x16_cabac(cabac, mb_x, mb_y, pred0)
      when 2 # 16x8
        decode_b_16x8_cabac(cabac, mb_x, mb_y, pred0, pred1)
      when 3 # 8x16
        decode_b_8x16_cabac(cabac, mb_x, mb_y, pred0, pred1)
      when 4 # B_8x8
        no_sub_lt_8x8 = decode_b_8x8_cabac(cabac, mb_x, mb_y)
      else
        raise Error.new("Invalid CABAC B mb_type #{mb_type}")
      end

      decode_inter_residual_cabac(cabac, mb_idx, mb_x, mb_y, no_sub_lt_8x8)
    end

    private def decode_b_16x16_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, pred : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      use_l0 = (pred & 1) != 0
      use_l1 = (pred & 2) != 0

      r0 = if use_l0
             @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0
           else
             -1
           end
      r1 = if use_l1
             @cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, x4 - 1, y4), cabac_ref_idx_cond(1, x4, y4 - 1)) : 0
           else
             -1
           end

      mvx0 = 0; mvy0 = 0
      if use_l0
        mvdx = cabac.decode_mvd(false, cabac_abs_mvd(0, false, x4 - 1, y4) + cabac_abs_mvd(0, false, x4, y4 - 1))
        mvdy = cabac.decode_mvd(true, cabac_abs_mvd(0, true, x4 - 1, y4) + cabac_abs_mvd(0, true, x4, y4 - 1))
        pmvx, pmvy = predict_mv_list(0, x4, y4, 4, 4, r0, 0)
        mvx0 = pmvx + mvdx; mvy0 = pmvy + mvdy
        set_block_mvd(0, x4, y4, 4, 4, mvdx.to_i16, mvdy.to_i16)
      else
        set_block_mvd(0, x4, y4, 4, 4, 0_i16, 0_i16)
      end

      mvx1 = 0; mvy1 = 0
      if use_l1
        mvdx = cabac.decode_mvd(false, cabac_abs_mvd(1, false, x4 - 1, y4) + cabac_abs_mvd(1, false, x4, y4 - 1))
        mvdy = cabac.decode_mvd(true, cabac_abs_mvd(1, true, x4 - 1, y4) + cabac_abs_mvd(1, true, x4, y4 - 1))
        pmvx, pmvy = predict_mv_list(1, x4, y4, 4, 4, r1, 0)
        mvx1 = pmvx + mvdx; mvy1 = pmvy + mvdy
        set_block_mvd(1, x4, y4, 4, 4, mvdx.to_i16, mvdy.to_i16)
      else
        set_block_mvd(1, x4, y4, 4, 4, 0_i16, 0_i16)
      end

      ref0 = use_l0 ? ref_frame_for_list(0, r0) : nil
      ref1 = use_l1 ? ref_frame_for_list(1, r1) : nil
      set_block_inter_state_dual(
        x4, y4, 4, 4,
        r0.to_i8, ref0 ? ref0.pic_id : -1, ref0 ? ref0.poc : 0, mvx0.to_i16, mvy0.to_i16,
        r1.to_i8, ref1 ? ref1.pic_id : -1, ref1 ? ref1.poc : 0, mvx1.to_i16, mvy1.to_i16,
      )
      mc_bipred_partition(mb_x * 16, mb_y * 16, 0, 0, 16, 16, r0, mvx0, mvy0, r1, mvx1, mvy1)
    end

    private def decode_b_16x8_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, pred0 : Int32, pred1 : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      u0_l0 = (pred0 & 1) != 0; u0_l1 = (pred0 & 2) != 0
      u1_l0 = (pred1 & 1) != 0; u1_l1 = (pred1 & 2) != 0

      # 1. ref_idx_l0 for part 0 & part 1
      r0_l0 = u0_l0 ? (@cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0) : -1
      set_block_ref_only(0, x4, y4, 4, 2, r0_l0.to_i8, false)
      r1_l0 = u1_l0 ? (@cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4 + 2), cabac_ref_idx_cond(0, x4, y4 + 1)) : 0) : -1
      set_block_ref_only(0, x4, y4 + 2, 4, 2, r1_l0.to_i8, false)

      # 2. ref_idx_l1 for part 0 & part 1
      r0_l1 = u0_l1 ? (@cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, x4 - 1, y4), cabac_ref_idx_cond(1, x4, y4 - 1)) : 0) : -1
      set_block_ref_only(1, x4, y4, 4, 2, r0_l1.to_i8, false)
      r1_l1 = u1_l1 ? (@cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, x4 - 1, y4 + 2), cabac_ref_idx_cond(1, x4, y4 + 1)) : 0) : -1
      set_block_ref_only(1, x4, y4 + 2, 4, 2, r1_l1.to_i8, false)

      # 3. mvd_l0 for part 0 & part 1
      mv0x0, mv0y0 = decode_b_part_mv_cabac(cabac, 0, x4, y4, 4, 2, r0_l0, 1)
      mv1x0, mv1y0 = decode_b_part_mv_cabac(cabac, 0, x4, y4 + 2, 4, 2, r1_l0, 2)

      # 4. mvd_l1 for part 0 & part 1
      mv0x1, mv0y1 = decode_b_part_mv_cabac(cabac, 1, x4, y4, 4, 2, r0_l1, 1)
      mv1x1, mv1y1 = decode_b_part_mv_cabac(cabac, 1, x4, y4 + 2, 4, 2, r1_l1, 2)

      mc_bipred_partition(mb_x * 16, mb_y * 16, 0, 0, 16, 8, r0_l0, mv0x0, mv0y0, r0_l1, mv0x1, mv0y1)
      mc_bipred_partition(mb_x * 16, mb_y * 16, 0, 8, 16, 8, r1_l0, mv1x0, mv1y0, r1_l1, mv1x1, mv1y1)
    end

    private def decode_b_8x16_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, pred0 : Int32, pred1 : Int32) : Nil
      x4 = mb_x * 4; y4 = mb_y * 4
      u0_l0 = (pred0 & 1) != 0; u0_l1 = (pred0 & 2) != 0
      u1_l0 = (pred1 & 1) != 0; u1_l1 = (pred1 & 2) != 0

      r0_l0 = u0_l0 ? (@cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 - 1, y4), cabac_ref_idx_cond(0, x4, y4 - 1)) : 0) : -1
      set_block_ref_only(0, x4, y4, 2, 4, r0_l0.to_i8, false)
      r1_l0 = u1_l0 ? (@cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, x4 + 1, y4), cabac_ref_idx_cond(0, x4 + 2, y4 - 1)) : 0) : -1
      set_block_ref_only(0, x4 + 2, y4, 2, 4, r1_l0.to_i8, false)

      r0_l1 = u0_l1 ? (@cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, x4 - 1, y4), cabac_ref_idx_cond(1, x4, y4 - 1)) : 0) : -1
      set_block_ref_only(1, x4, y4, 2, 4, r0_l1.to_i8, false)
      r1_l1 = u1_l1 ? (@cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, x4 + 1, y4), cabac_ref_idx_cond(1, x4 + 2, y4 - 1)) : 0) : -1
      set_block_ref_only(1, x4 + 2, y4, 2, 4, r1_l1.to_i8, false)

      mv0x0, mv0y0 = decode_b_part_mv_cabac(cabac, 0, x4, y4, 2, 4, r0_l0, 3)
      mv1x0, mv1y0 = decode_b_part_mv_cabac(cabac, 0, x4 + 2, y4, 2, 4, r1_l0, 4)

      mv0x1, mv0y1 = decode_b_part_mv_cabac(cabac, 1, x4, y4, 2, 4, r0_l1, 3)
      mv1x1, mv1y1 = decode_b_part_mv_cabac(cabac, 1, x4 + 2, y4, 2, 4, r1_l1, 4)

      mc_bipred_partition(mb_x * 16, mb_y * 16, 0, 0, 8, 16, r0_l0, mv0x0, mv0y0, r0_l1, mv0x1, mv0y1)
      mc_bipred_partition(mb_x * 16, mb_y * 16, 8, 0, 8, 16, r1_l0, mv1x0, mv1y0, r1_l1, mv1x1, mv1y1)
    end

    private def decode_b_8x8_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32) : Bool
      sub_types = StaticArray(Int32, 4).new { cabac.decode_sub_mb_type_b }
      r0_sub = StaticArray(Int32, 4).new(-1)
      r1_sub = StaticArray(Int32, 4).new(-1)
      no_sub_lt_8x8 = true

      # 1. ref_idx_l0 for all 4 sub-MBs
      4.times do |sub|
        sub_shape, pred = B_SUB_MB_INFO[sub_types[sub]]
        if sub_shape == 0
          no_sub_lt_8x8 = false unless @cur_direct_8x8_inference
        elsif sub_shape != 1
          no_sub_lt_8x8 = false
        end
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        if sub_shape != 0 && (pred & 1) != 0
          r0 = @cur_num_ref_l0 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(0, sx4 - 1, sy4), cabac_ref_idx_cond(0, sx4, sy4 - 1)) : 0
          r0_sub[sub] = r0
          set_block_ref_only(0, sx4, sy4, 2, 2, r0.to_i8, false)
        else
          set_block_ref_only(0, sx4, sy4, 2, 2, -1_i8, sub_shape == 0)
        end
      end

      # 2. ref_idx_l1 for all 4 sub-MBs
      4.times do |sub|
        sub_shape, pred = B_SUB_MB_INFO[sub_types[sub]]
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        if sub_shape != 0 && (pred & 2) != 0
          r1 = @cur_num_ref_l1 > 1 ? cabac.decode_ref_idx(cabac_ref_idx_cond(1, sx4 - 1, sy4), cabac_ref_idx_cond(1, sx4, sy4 - 1)) : 0
          r1_sub[sub] = r1
          set_block_ref_only(1, sx4, sy4, 2, 2, r1.to_i8, false)
        else
          set_block_ref_only(1, sx4, sy4, 2, 2, -1_i8, sub_shape == 0)
        end
      end

      # 3. mvd_l0 for all 4 sub-MBs (and derive direct sub-MBs before MV prediction if needed?
      # Note: H.264 derives direct MVs per sub-MB; if a sub-MB is Direct_8x8, derive it now so
      # subsequent sub-MBs can predict MVs from it!)
      4.times do |sub|
        sub_shape, pred = B_SUB_MB_INFO[sub_types[sub]]
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        if sub_shape == 0
          set_block_mvd(0, sx4, sy4, 2, 2, 0_i16, 0_i16)
          set_block_mvd(1, sx4, sy4, 2, 2, 0_i16, 0_i16)
          derive_b_direct_8x8(mb_x, mb_y, SUB_MB_X4[sub], SUB_MB_Y4[sub])
        else
          decode_b_sub_mv_cabac(cabac, 0, sub_shape, sx4, sy4, r0_sub[sub])
        end
      end

      # 4. mvd_l1 for all 4 sub-MBs
      4.times do |sub|
        sub_shape, _pred = B_SUB_MB_INFO[sub_types[sub]]
        next if sub_shape == 0
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        decode_b_sub_mv_cabac(cabac, 1, sub_shape, sx4, sy4, r1_sub[sub])
      end

      # 5. Motion compensate all non-direct sub-MB partitions
      w4 = @mb_w * 4
      4.times do |sub|
        sub_shape, _pred = B_SUB_MB_INFO[sub_types[sub]]
        next if sub_shape == 0
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        lx = SUB_MB_X4[sub] * 4
        ly = SUB_MB_Y4[sub] * 4
        r0 = r0_sub[sub]
        r1 = r1_sub[sub]
        case sub_shape
        when 1 # 8x8
          idx = sy4 * w4 + sx4
          mc_bipred_partition(mb_x * 16, mb_y * 16, lx, ly, 8, 8, r0, @mv_x[idx].to_i32, @mv_y[idx].to_i32, r1, @mv_l1_x[idx].to_i32, @mv_l1_y[idx].to_i32)
        when 2 # 8x4 x 2
          2.times do |p|
            idx = (sy4 + p) * w4 + sx4
            mc_bipred_partition(mb_x * 16, mb_y * 16, lx, ly + p * 4, 8, 4, r0, @mv_x[idx].to_i32, @mv_y[idx].to_i32, r1, @mv_l1_x[idx].to_i32, @mv_l1_y[idx].to_i32)
          end
        when 3 # 4x8 x 2
          2.times do |p|
            idx = sy4 * w4 + sx4 + p
            mc_bipred_partition(mb_x * 16, mb_y * 16, lx + p * 4, ly, 4, 8, r0, @mv_x[idx].to_i32, @mv_y[idx].to_i32, r1, @mv_l1_x[idx].to_i32, @mv_l1_y[idx].to_i32)
          end
        when 4 # 4x4 x 4
          4.times do |p|
            dx4 = p & 1; dy4 = p >> 1
            idx = (sy4 + dy4) * w4 + sx4 + dx4
            mc_bipred_partition(mb_x * 16, mb_y * 16, lx + dx4 * 4, ly + dy4 * 4, 4, 4, r0, @mv_x[idx].to_i32, @mv_y[idx].to_i32, r1, @mv_l1_x[idx].to_i32, @mv_l1_y[idx].to_i32)
          end
        end
      end

      no_sub_lt_8x8
    end

    private def decode_b_sub_mv_cabac(cabac : CabacDecoder, list_idx : Int32, sub_shape : Int32, sx4 : Int32, sy4 : Int32, ridx : Int32) : Nil
      case sub_shape
      when 1 # 8x8
        decode_b_part_mv_cabac(cabac, list_idx, sx4, sy4, 2, 2, ridx, 0)
      when 2 # 8x4 x 2
        decode_b_part_mv_cabac(cabac, list_idx, sx4, sy4, 2, 1, ridx, 0)
        decode_b_part_mv_cabac(cabac, list_idx, sx4, sy4 + 1, 2, 1, ridx, 0)
      when 3 # 4x8 x 2
        decode_b_part_mv_cabac(cabac, list_idx, sx4, sy4, 1, 2, ridx, 0)
        decode_b_part_mv_cabac(cabac, list_idx, sx4 + 1, sy4, 1, 2, ridx, 0)
      when 4 # 4x4 x 4
        4.times do |p|
          dx4 = p & 1; dy4 = p >> 1
          decode_b_part_mv_cabac(cabac, list_idx, sx4 + dx4, sy4 + dy4, 1, 1, ridx, 0)
        end
      end
    end

    private def decode_b_part_mv_cabac(cabac : CabacDecoder, list_idx : Int32, x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ridx : Int32, dir_mode : Int32) : Tuple(Int32, Int32)
      if ridx < 0
        set_block_list_state(list_idx, x4, y4, w4, h4, -1_i8, -1, 0, 0_i16, 0_i16)
        set_block_mvd(list_idx, x4, y4, w4, h4, 0_i16, 0_i16)
        return {0, 0}
      end
      mvdx = cabac.decode_mvd(false, cabac_abs_mvd(list_idx, false, x4 - 1, y4) + cabac_abs_mvd(list_idx, false, x4, y4 - 1))
      mvdy = cabac.decode_mvd(true, cabac_abs_mvd(list_idx, true, x4 - 1, y4) + cabac_abs_mvd(list_idx, true, x4, y4 - 1))
      pmvx, pmvy = predict_mv_list(list_idx, x4, y4, w4, h4, ridx, dir_mode)
      mvx = pmvx + mvdx; mvy = pmvy + mvdy
      ref = ref_frame_for_list(list_idx, ridx)
      set_block_list_state(list_idx, x4, y4, w4, h4, ridx.to_i8, ref.pic_id, ref.poc, mvx.to_i16, mvy.to_i16)
      set_block_mvd(list_idx, x4, y4, w4, h4, mvdx.to_i16, mvdy.to_i16)
      {mvx, mvy}
    end

    private def set_block_ref_only(list_idx : Int32, x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ridx : Int8, direct : Bool) : Nil
      w_all = @mb_w * 4
      h4.times do |r|
        off = (y4 + r) * w_all + x4
        w4.times do |c|
          idx = off + c
          if list_idx == 0
            @ref_idx[idx] = ridx
          else
            @ref_idx_l1[idx] = ridx
          end
          @blk_direct[idx] = direct
        end
      end
    end

    private def set_block_list_state(list_idx : Int32, x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ridx : Int8, pid : Int32, poc : Int32, mvx : Int16, mvy : Int16) : Nil
      w_all = @mb_w * 4
      if list_idx == 0
        h4.times do |r|
          off = (y4 + r) * w_all + x4
          w4.times do |c|
            idx = off + c
            @ref_idx[idx] = ridx
            @ref_pic_id[idx] = pid
            @ref_poc_l0[idx] = poc
            @mv_x[idx] = mvx
            @mv_y[idx] = mvy
            @blk_direct[idx] = false
          end
        end
      else
        h4.times do |r|
          off = (y4 + r) * w_all + x4
          w4.times do |c|
            idx = off + c
            @ref_idx_l1[idx] = ridx
            @ref_pic_id_l1[idx] = pid
            @ref_poc_l1[idx] = poc
            @mv_l1_x[idx] = mvx
            @mv_l1_y[idx] = mvy
            @blk_direct[idx] = false
          end
        end
      end
    end

    # --- CABAC Inter Residual & Chroma Reconstruction ---

    private def decode_inter_residual_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32, no_sub_lt_8x8 : Bool) : Nil
      cbp_luma = cabac.decode_cbp_luma(cabac_neighbor_cbp_luma(mb_x - 1, mb_y), cabac_neighbor_cbp_luma(mb_x, mb_y - 1))
      cbp_chroma = cabac.decode_cbp_chroma(cabac_neighbor_cbp_chroma(mb_x - 1, mb_y), cabac_neighbor_cbp_chroma(mb_x, mb_y - 1))
      @mb_cbp_luma[mb_idx] = cbp_luma
      @mb_cbp_chroma[mb_idx] = cbp_chroma
      @cbf_luma_dc[mb_idx] = 0_u8

      t8x8 = if @cur_transform_8x8_mode && cbp_luma != 0 && no_sub_lt_8x8
               cabac.decode_transform_size_8x8_flag(cabac_t8x8_cond(mb_x - 1, mb_y), cabac_t8x8_cond(mb_x, mb_y - 1))
             else
               false
             end
      @mb_transform_8x8[mb_idx] = t8x8

      if cbp_luma == 0 && cbp_chroma == 0
        @prev_mb_qp_delta_nonzero = false
        @cbf_cb_dc[mb_idx] = 0_u8
        @cbf_cr_dc[mb_idx] = 0_u8
        copy_mb_pred_to_frame(mb_x, mb_y)
        clear_mb_nnz(mb_x, mb_y)
      else
        update_qp_cabac(cabac)
        if t8x8
          decode_inter_luma_8x8_cabac(cabac, mb_x, mb_y, cbp_luma)
        else
          decode_inter_luma_4x4_cabac(cabac, mb_x, mb_y, cbp_luma)
        end
        decode_and_reconstruct_chroma_cabac(cabac, mb_idx, mb_x, mb_y, cbp_chroma, cur_intra: false)
      end
      @mb_qp[mb_idx] = @cur_qp
    end

    private def decode_inter_luma_4x4_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, cbp_luma : Int32) : Nil
      coeffs = StaticArray(Int32, 16).new(0)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16
      sl = active_scaling_4x4(3)

      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        pred_ptr = @pred_y.to_unsafe + by4 * 4 * 16 + bx4 * 4

        if (cbp_luma & (1 << (blk_idx >> 2))) != 0
          coeffs.to_unsafe.clear(16)
          tc = cabac.decode_residual_block(coeffs.to_unsafe, 2, 16, 0, cabac_cbf_ctx_luma_4x4(x4, y4, false))
          set_nnz_y(x4, y4, tc.to_u8)
          if tc > 0
            Transform.dequant_inverse_4x4(coeffs.to_unsafe, res.to_unsafe, @cur_qp, scaling_list: sl)
            add_res_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16, res.to_unsafe)
          else
            copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
          end
        else
          set_nnz_y(x4, y4, 0_u8)
          copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
        end
      end
    end

    private def decode_inter_luma_8x8_cabac(cabac : CabacDecoder, mb_x : Int32, mb_y : Int32, cbp_luma : Int32) : Nil
      coeffs8 = StaticArray(Int32, 64).new(0)
      res8 = StaticArray(Int32, 64).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16
      sl = active_scaling_8x8(1)

      4.times do |blk8|
        bx4 = SUB_MB_X4[blk8]
        by4 = SUB_MB_Y4[blk8]
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        pred_ptr = @pred_y.to_unsafe + by4 * 4 * 16 + bx4 * 4

        if (cbp_luma & (1 << blk8)) != 0
          coeffs8.to_unsafe.clear(64)
          tc = cabac.decode_residual_block(coeffs8.to_unsafe, 5, 64, 0, 0)
          nnz_val = tc > 0 ? 1_u8 : 0_u8
          2.times { |r| 2.times { |c| set_nnz_y(x4 + c, y4 + r, nnz_val) } }
          if tc > 0
            Transform.dequant_inverse_8x8(coeffs8.to_unsafe, res8.to_unsafe, @cur_qp, scaling_list: sl)
            add_res_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16, res8.to_unsafe)
          else
            copy_pred_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
          end
        else
          2.times { |r| 2.times { |c| set_nnz_y(x4 + c, y4 + r, 0_u8) } }
          copy_pred_8x8(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
        end
      end
    end

    private def decode_and_reconstruct_chroma_cabac(cabac : CabacDecoder, mb_idx : Int32, mb_x : Int32, mb_y : Int32, cbp_chroma : Int32, *, cur_intra : Bool) : Nil
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      if cbp_chroma == 0
        @cbf_cb_dc[mb_idx] = 0_u8
        @cbf_cr_dc[mb_idx] = 0_u8
        clear_mb_nnz_c(mb_x, mb_y)
        8.times do |row|
          off = (cy0 + row) * @stride_c + cx0
          (@cur_u.to_unsafe + off).copy_from(@pred_u.to_unsafe + row * 8, 8)
          (@cur_v.to_unsafe + off).copy_from(@pred_v.to_unsafe + row * 8, 8)
        end
        return
      end

      @chroma_u_dc.to_unsafe.clear(4)
      @chroma_v_dc.to_unsafe.clear(4)
      tc_u = cabac.decode_residual_block(@chroma_u_dc.to_unsafe, 3, 4, 0, cabac_cbf_ctx_chroma_dc(mb_x, mb_y, 1, cur_intra), zigzag: false)
      tc_v = cabac.decode_residual_block(@chroma_v_dc.to_unsafe, 3, 4, 0, cabac_cbf_ctx_chroma_dc(mb_x, mb_y, 2, cur_intra), zigzag: false)
      @cbf_cb_dc[mb_idx] = tc_u > 0 ? 1_u8 : 0_u8
      @cbf_cr_dc[mb_idx] = tc_v > 0 ? 1_u8 : 0_u8

      @chroma_u_blocks.to_unsafe.clear(64)
      @chroma_v_blocks.to_unsafe.clear(64)
      if cbp_chroma == 2
        decode_chroma_ac_plane_cabac(cabac, @chroma_u_blocks.to_unsafe, @nnz_u, mb_x, mb_y, cur_intra)
        decode_chroma_ac_plane_cabac(cabac, @chroma_v_blocks.to_unsafe, @nnz_v, mb_x, mb_y, cur_intra)
      else
        clear_mb_nnz_c(mb_x, mb_y)
      end

      qp_cb = Transform::CHROMA_QP[(@cur_qp + @cur_chroma_qp_offset).clamp(0, 51)]
      qp_cr = Transform::CHROMA_QP[(@cur_qp + @cur_second_chroma_qp_offset).clamp(0, 51)]
      sl_cb = active_scaling_4x4(cur_intra ? 1 : 4)
      sl_cr = active_scaling_4x4(cur_intra ? 2 : 5)
      reconstruct_chroma_plane(@chroma_u_dc.to_unsafe, @chroma_u_blocks.to_unsafe, @pred_u.to_unsafe, @cur_u.to_unsafe, cx0, cy0, qp_cb, sl_cb)
      reconstruct_chroma_plane(@chroma_v_dc.to_unsafe, @chroma_v_blocks.to_unsafe, @pred_v.to_unsafe, @cur_v.to_unsafe, cx0, cy0, qp_cr, sl_cr)
    end

    private def decode_chroma_ac_plane_cabac(cabac : CabacDecoder, blocks : Pointer(Int32), nnz : Slice(UInt8), mb_x : Int32, mb_y : Int32, cur_intra : Bool) : Nil
      4.times do |blk_idx|
        x2 = mb_x * 2 + CHROMA_X4[blk_idx]
        y2 = mb_y * 2 + CHROMA_Y4[blk_idx]
        tc = cabac.decode_residual_block(blocks + blk_idx * 16, 4, 15, 1, cabac_cbf_ctx_chroma_ac(nnz, x2, y2, cur_intra))
        set_nnz_c(nnz, x2, y2, tc.to_u8)
      end
    end

    @[AlwaysInline]
    private def copy_pred_8x8(dst : Pointer(UInt8), dst_stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), pred_stride : Int32) : Nil
      8.times do |row|
        (dst + (y0 + row) * dst_stride + x0).copy_from(pred + row * pred_stride, 8)
      end
    end

    @[AlwaysInline]
    private def add_res_8x8(dst : Pointer(UInt8), dst_stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), pred_stride : Int32, res : Pointer(Int32)) : Nil
      8.times do |row|
        d_row = dst + (y0 + row) * dst_stride + x0
        p_row = pred + row * pred_stride
        r_row = res + row * 8
        8.times do |col|
          d_row[col] = (p_row[col].to_i32 + r_row[col]).clamp(0, 255).to_u8
        end
      end
    end
  end
end
