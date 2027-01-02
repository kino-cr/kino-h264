module Kino::H264
  class Decoder
    # B-slice macroblock partition types (H.264 Table 7-14):
    # Each entry is {shape, pred0, pred1} where:
    #   shape: 0=Direct16x16, 1=16x16, 2=16x8, 3=8x16, 4=8x8
    #   pred:  1=L0, 2=L1, 3=Bi (0=none)
    private B_MB_INFO = StaticArray[
      {0, 0, 0}, # 0: B_Direct_16x16
      {1, 1, 0}, # 1: B_L0_16x16
      {1, 2, 0}, # 2: B_L1_16x16
      {1, 3, 0}, # 3: B_Bi_16x16
      {2, 1, 1}, # 4: B_L0_L0_16x8
      {3, 1, 1}, # 5: B_L0_L0_8x16
      {2, 2, 2}, # 6: B_L1_L1_16x8
      {3, 2, 2}, # 7: B_L1_L1_8x16
      {2, 1, 2}, # 8: B_L0_L1_16x8
      {3, 1, 2}, # 9: B_L0_L1_8x16
      {2, 2, 1}, # 10: B_L1_L0_16x8
      {3, 2, 1}, # 11: B_L1_L0_8x16
      {2, 1, 3}, # 12: B_L0_Bi_16x8
      {3, 1, 3}, # 13: B_L0_Bi_8x16
      {2, 2, 3}, # 14: B_L1_Bi_16x8
      {3, 2, 3}, # 15: B_L1_Bi_8x16
      {2, 3, 1}, # 16: B_Bi_L0_16x8
      {3, 3, 1}, # 17: B_Bi_L0_8x16
      {2, 3, 2}, # 18: B_Bi_L1_16x8
      {3, 3, 2}, # 19: B_Bi_L1_8x16
      {2, 3, 3}, # 20: B_Bi_Bi_16x8
      {3, 3, 3}, # 21: B_Bi_Bi_8x16
      {4, 0, 0}, # 22: B_8x8
    ]

    # B-slice sub-MB partition types (H.264 Table 7-18):
    # {sub_shape, pred} where sub_shape: 0=Direct8x8, 1=8x8, 2=8x4, 3=4x8, 4=4x4
    private B_SUB_MB_INFO = StaticArray[
      {0, 0}, # 0: B_Direct_8x8
      {1, 1}, # 1: B_L0_8x8
      {1, 2}, # 2: B_L1_8x8
      {1, 3}, # 3: B_Bi_8x8
      {2, 1}, # 4: B_L0_8x4
      {3, 1}, # 5: B_L0_4x8
      {2, 2}, # 6: B_L1_8x4
      {3, 2}, # 7: B_L1_4x8
      {2, 3}, # 8: B_Bi_8x4
      {3, 3}, # 9: B_Bi_4x8
      {4, 1}, # 10: B_L0_4x4
      {4, 2}, # 11: B_L1_4x4
      {4, 3}, # 12: B_Bi_4x4
    ]

    # Predicts MV for list `list_idx` (0=L0, 1=L1).
    private def predict_mv_list(list_idx : Int32, x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ref_idx : Int32, dir_mode : Int32) : Tuple(Int32, Int32)
      na = fetch_mv_neighbor_list(list_idx, x4 - 1, y4)
      nb = fetch_mv_neighbor_list(list_idx, x4, y4 - 1)
      nc = fetch_mv_neighbor_list(list_idx, x4 + w4, y4 - 1)
      nc = fetch_mv_neighbor_list(list_idx, x4 - 1, y4 - 1) unless nc.avail

      if dir_override = directional_mv_override(dir_mode, ref_idx, na, nb, nc)
        return dir_override
      end
      return {na.mvx, na.mvy} if !nb.avail && !nc.avail && na.avail

      select_mv_by_ref(na, nb, nc, ref_idx)
    end

    private def fetch_mv_neighbor_list(list_idx : Int32, nx4 : Int32, ny4 : Int32) : MvNeighbor
      w4 = @mb_w * 4
      h4 = @mb_h * 4
      return MvNeighbor.new(false, -2, 0, 0) if nx4 < 0 || ny4 < 0 || nx4 >= w4 || ny4 >= h4
      mb_idx = (ny4 >> 2) * @mb_w + (nx4 >> 2)
      return MvNeighbor.new(false, -2, 0, 0) unless @mb_slice_id[mb_idx] == @cur_slice_id
      idx = ny4 * w4 + nx4
      if list_idx == 0
        ridx = @ref_idx[idx].to_i32
        return MvNeighbor.new(false, -2, 0, 0) if ridx == -2
        MvNeighbor.new(true, ridx, @mv_x[idx].to_i32, @mv_y[idx].to_i32)
      else
        ridx = @ref_idx_l1[idx].to_i32
        return MvNeighbor.new(false, -2, 0, 0) if ridx == -2
        MvNeighbor.new(true, ridx, @mv_l1_x[idx].to_i32, @mv_l1_y[idx].to_i32)
      end
    end

    private def ref_frame_for_list(list_idx : Int32, ref_idx : Int32) : RefFrame
      list = list_idx == 0 ? @ref_list_l0 : @ref_list_l1
      if ref_idx >= 0 && ref_idx < list.size
        list[ref_idx]
      elsif !list.empty?
        list[0]
      else
        raise Error.new("Inter slice references missing DPB frame (list=#{list_idx}, ref_idx=#{ref_idx})")
      end
    end

    private def set_block_inter_state_dual(
      x4 : Int32,
      y4 : Int32,
      w4 : Int32,
      h4 : Int32,
      r0 : Int8,
      pid0 : Int32,
      poc0 : Int32,
      mvx0 : Int16,
      mvy0 : Int16,
      r1 : Int8,
      pid1 : Int32,
      poc1 : Int32,
      mvx1 : Int16,
      mvy1 : Int16,
      direct : Bool = false,
    ) : Nil
      w_all = @mb_w * 4
      h4.times do |row|
        off = (y4 + row) * w_all + x4
        w4.times do |col|
          idx = off + col
          @ref_idx[idx] = r0
          @ref_pic_id[idx] = pid0
          @ref_poc_l0[idx] = poc0
          @mv_x[idx] = mvx0
          @mv_y[idx] = mvy0
          @ref_idx_l1[idx] = r1
          @ref_pic_id_l1[idx] = pid1
          @ref_poc_l1[idx] = poc1
          @mv_l1_x[idx] = mvx1
          @mv_l1_y[idx] = mvy1
          @blk_direct[idx] = direct
        end
      end
    end

    # Motion-compensates a single or bi-predicted partition into `@pred_y/@pred_u/@pred_v`
    # (or directly into `@cur_y/@cur_u/@cur_v` when `direct_to_frame: true`),
    # applying explicit or implicit weighted prediction per H.264 §8.4.2.3.
    private def mc_bipred_partition(
      mb_px : Int32,
      mb_py : Int32,
      lx : Int32,
      ly : Int32,
      bw : Int32,
      bh : Int32,
      r0 : Int32,
      mvx0 : Int32,
      mvy0 : Int32,
      r1 : Int32,
      mvx1 : Int32,
      mvy1 : Int32,
      *,
      direct_to_frame : Bool = false,
    ) : Nil
      has_l0 = r0 >= 0
      has_l1 = r1 >= 0
      dst_y = direct_to_frame ? (@cur_y.to_unsafe + (mb_py + ly) * @stride_y + mb_px + lx) : (@pred_y.to_unsafe + ly * 16 + lx)
      dst_y_stride = direct_to_frame ? @stride_y : 16
      cx = lx >> 1
      cy = ly >> 1
      cw = bw >> 1
      ch = bh >> 1
      dst_u = direct_to_frame ? (@cur_u.to_unsafe + ((mb_py >> 1) + cy) * @stride_c + (mb_px >> 1) + cx) : (@pred_u.to_unsafe + cy * 8 + cx)
      dst_v = direct_to_frame ? (@cur_v.to_unsafe + ((mb_py >> 1) + cy) * @stride_c + (mb_px >> 1) + cx) : (@pred_v.to_unsafe + cy * 8 + cx)
      dst_c_stride = direct_to_frame ? @stride_c : 8

      if has_l0 && !has_l1
        ref0 = ref_frame_for_list(0, r0)
        InterPred.mc_luma(ref0.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16, dst_y, dst_y_stride, mb_px + lx, mb_py + ly, bw, bh, mvx0, mvy0)
        InterPred.mc_chroma(ref0.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_u, dst_c_stride, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx0, mvy0)
        InterPred.mc_chroma(ref0.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_v, dst_c_stride, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx0, mvy0)
        if pwt = @cur_pred_weight
          if r0 < pwt.l0.size
            we = pwt.l0[r0]
            InterPred.weight_uni(dst_y, dst_y, dst_y_stride, bw, bh, pwt.luma_log2_weight_denom, we.luma_weight, we.luma_offset)
            InterPred.weight_uni(dst_u, dst_u, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, we.cb_weight, we.cb_offset)
            InterPred.weight_uni(dst_v, dst_v, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, we.cr_weight, we.cr_offset)
          end
        end
      elsif !has_l0 && has_l1
        ref1 = ref_frame_for_list(1, r1)
        InterPred.mc_luma(ref1.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16, dst_y, dst_y_stride, mb_px + lx, mb_py + ly, bw, bh, mvx1, mvy1)
        InterPred.mc_chroma(ref1.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_u, dst_c_stride, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx1, mvy1)
        InterPred.mc_chroma(ref1.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_v, dst_c_stride, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx1, mvy1)
        if pwt = @cur_pred_weight
          if r1 < pwt.l1.size
            we = pwt.l1[r1]
            InterPred.weight_uni(dst_y, dst_y, dst_y_stride, bw, bh, pwt.luma_log2_weight_denom, we.luma_weight, we.luma_offset)
            InterPred.weight_uni(dst_u, dst_u, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, we.cb_weight, we.cb_offset)
            InterPred.weight_uni(dst_v, dst_v, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, we.cr_weight, we.cr_offset)
          end
        end
      else
        # Bi-prediction (both L0 and L1)
        ref0 = ref_frame_for_list(0, r0)
        ref1 = ref_frame_for_list(1, r1)
        tmp_y0 = @tmp_bipred_y0.to_unsafe
        tmp_y1 = @tmp_bipred_y1.to_unsafe
        tmp_u0 = @tmp_bipred_u0.to_unsafe
        tmp_u1 = @tmp_bipred_u1.to_unsafe
        tmp_v0 = @tmp_bipred_v0.to_unsafe
        tmp_v1 = @tmp_bipred_v1.to_unsafe

        InterPred.mc_luma(ref0.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16, tmp_y0, 16, mb_px + lx, mb_py + ly, bw, bh, mvx0, mvy0)
        InterPred.mc_luma(ref1.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16, tmp_y1, 16, mb_px + lx, mb_py + ly, bw, bh, mvx1, mvy1)
        InterPred.mc_chroma(ref0.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8, tmp_u0, 8, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx0, mvy0)
        InterPred.mc_chroma(ref1.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8, tmp_u1, 8, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx1, mvy1)
        InterPred.mc_chroma(ref0.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8, tmp_v0, 8, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx0, mvy0)
        InterPred.mc_chroma(ref1.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8, tmp_v1, 8, (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx1, mvy1)

        if pwt = @cur_pred_weight
          if r0 < pwt.l0.size && r1 < pwt.l1.size
            w0 = pwt.l0[r0]
            w1 = pwt.l1[r1]
            weight_bi_to_dst(tmp_y0, tmp_y1, 16, dst_y, dst_y_stride, bw, bh, pwt.luma_log2_weight_denom, w0.luma_weight, w0.luma_offset, w1.luma_weight, w1.luma_offset)
            weight_bi_to_dst(tmp_u0, tmp_u1, 8, dst_u, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, w0.cb_weight, w0.cb_offset, w1.cb_weight, w1.cb_offset)
            weight_bi_to_dst(tmp_v0, tmp_v1, 8, dst_v, dst_c_stride, cw, ch, pwt.chroma_log2_weight_denom, w0.cr_weight, w0.cr_offset, w1.cr_weight, w1.cr_offset)
            return
          end
        elsif @cur_weighted_bipred_idc == 2
          w0, w1 = InterPred.compute_implicit_weights(@cur_poc, ref0.poc, ref1.poc, ref0.long_term?, ref1.long_term?)
          implicit_bi_to_dst(tmp_y0, tmp_y1, 16, dst_y, dst_y_stride, bw, bh, w0, w1)
          implicit_bi_to_dst(tmp_u0, tmp_u1, 8, dst_u, dst_c_stride, cw, ch, w0, w1)
          implicit_bi_to_dst(tmp_v0, tmp_v1, 8, dst_v, dst_c_stride, cw, ch, w0, w1)
          return
        end

        blend_bi_to_dst(tmp_y0, tmp_y1, 16, dst_y, dst_y_stride, bw, bh)
        blend_bi_to_dst(tmp_u0, tmp_u1, 8, dst_u, dst_c_stride, cw, ch)
        blend_bi_to_dst(tmp_v0, tmp_v1, 8, dst_v, dst_c_stride, cw, ch)
      end
    end

    private def blend_bi_to_dst(p0 : Pointer(UInt8), p1 : Pointer(UInt8), src_stride : Int32, dst : Pointer(UInt8), dst_stride : Int32, bw : Int32, bh : Int32) : Nil
      bh.times do |r|
        s = r * src_stride
        d = r * dst_stride
        bw.times { |c| dst[d + c] = ((p0[s + c].to_i32 + p1[s + c].to_i32 + 1) >> 1).to_u8 }
      end
    end

    private def implicit_bi_to_dst(p0 : Pointer(UInt8), p1 : Pointer(UInt8), src_stride : Int32, dst : Pointer(UInt8), dst_stride : Int32, bw : Int32, bh : Int32, w0 : Int32, w1 : Int32) : Nil
      bh.times do |r|
        s = r * src_stride
        d = r * dst_stride
        bw.times { |c| dst[d + c] = ((w0 * p0[s + c].to_i32 + w1 * p1[s + c].to_i32 + 32) >> 6).clamp(0, 255).to_u8 }
      end
    end

    private def weight_bi_to_dst(p0 : Pointer(UInt8), p1 : Pointer(UInt8), src_stride : Int32, dst : Pointer(UInt8), dst_stride : Int32, bw : Int32, bh : Int32, log2_denom : Int32, w0 : Int32, o0 : Int32, w1 : Int32, o1 : Int32) : Nil
      shift = log2_denom + 1
      round = 1 << log2_denom
      o_avg = (o0 + o1 + 1) >> 1
      bh.times do |r|
        s = r * src_stride
        d = r * dst_stride
        bw.times { |c| dst[d + c] = (((w0 * p0[s + c].to_i32 + w1 * p1[s + c].to_i32 + round) >> shift) + o_avg).clamp(0, 255).to_u8 }
      end
    end

    # --- B-Slice Direct Mode (H.264 §8.4.1.2) ---

    private def derive_b_direct_16x16(mb_x : Int32, mb_y : Int32, *, direct_to_frame : Bool) : Nil
      if @cur_direct_spatial
        derive_b_direct_spatial_sub(mb_x, mb_y, 0, 0, 4, 4, direct_to_frame: direct_to_frame)
      else
        derive_b_direct_temporal_sub(mb_x, mb_y, 0, 0, 4, 4, direct_to_frame: direct_to_frame)
      end
    end

    private def derive_b_direct_8x8(mb_x : Int32, mb_y : Int32, sub_x4 : Int32, sub_y4 : Int32) : Nil
      if @cur_direct_spatial
        derive_b_direct_spatial_sub(mb_x, mb_y, sub_x4, sub_y4, 2, 2, direct_to_frame: false)
      else
        derive_b_direct_temporal_sub(mb_x, mb_y, sub_x4, sub_y4, 2, 2, direct_to_frame: false)
      end
    end

    private def min_pos_ref(a : Int32, b : Int32, c : Int32) : Int32
      best = Int32::MAX
      best = a if a >= 0 && a < best
      best = b if b >= 0 && b < best
      best = c if c >= 0 && c < best
      best == Int32::MAX ? -1 : best
    end

    private def derive_b_direct_spatial_sub(mb_x : Int32, mb_y : Int32, sx4 : Int32, sy4 : Int32, w4 : Int32, h4 : Int32, *, direct_to_frame : Bool) : Nil
      mx4 = mb_x * 4
      my4 = mb_y * 4
      na0 = fetch_mv_neighbor_list(0, mx4 - 1, my4)
      nb0 = fetch_mv_neighbor_list(0, mx4, my4 - 1)
      nc0 = fetch_mv_neighbor_list(0, mx4 + 4, my4 - 1)
      nc0 = fetch_mv_neighbor_list(0, mx4 - 1, my4 - 1) unless nc0.avail

      na1 = fetch_mv_neighbor_list(1, mx4 - 1, my4)
      nb1 = fetch_mv_neighbor_list(1, mx4, my4 - 1)
      nc1 = fetch_mv_neighbor_list(1, mx4 + 4, my4 - 1)
      nc1 = fetch_mv_neighbor_list(1, mx4 - 1, my4 - 1) unless nc1.avail

      r0 = min_pos_ref(na0.avail ? na0.ref_idx : -1, nb0.avail ? nb0.ref_idx : -1, nc0.avail ? nc0.ref_idx : -1)
      r1 = min_pos_ref(na1.avail ? na1.ref_idx : -1, nb1.avail ? nb1.ref_idx : -1, nc1.avail ? nc1.ref_idx : -1)

      if r0 < 0 && r1 < 0
        ref0 = ref_frame_for_list(0, 0)
        ref1 = ref_frame_for_list(1, 0)
        set_block_inter_state_dual(mx4 + sx4, my4 + sy4, w4, h4, 0_i8, ref0.pic_id, ref0.poc, 0_i16, 0_i16, 0_i8, ref1.pic_id, ref1.poc, 0_i16, 0_i16, direct: true)
        mc_bipred_partition(mb_x * 16, mb_y * 16, sx4 * 4, sy4 * 4, w4 * 4, h4 * 4, 0, 0, 0, 0, 0, 0, direct_to_frame: direct_to_frame)
        return
      end

      pmvx0, pmvy0 = r0 >= 0 ? predict_mv_list(0, mx4, my4, 4, 4, r0, 0) : {0, 0}
      pmvx1, pmvy1 = r1 >= 0 ? predict_mv_list(1, mx4, my4, 4, 4, r1, 0) : {0, 0}
      ref0 = r0 >= 0 ? ref_frame_for_list(0, r0) : nil
      ref1 = r1 >= 0 ? ref_frame_for_list(1, r1) : nil
      pid0 = ref0 ? ref0.pic_id : -1
      poc0 = ref0 ? ref0.poc : 0
      pid1 = ref1 ? ref1.pic_id : -1
      poc1 = ref1 ? ref1.poc : 0

      col_pic = ref_frame_for_list(1, 0)
      step = @cur_direct_8x8_inference ? 2 : 1
      by = sy4
      while by < sy4 + h4
        bx = sx4
        while bx < sx4 + w4
          cx4 = @cur_direct_8x8_inference ? (mx4 + (bx < 2 ? 0 : 3)) : (mx4 + bx)
          cy4 = @cur_direct_8x8_inference ? (my4 + (by < 2 ? 0 : 3)) : (my4 + by)
          col_zero = colocated_zero?(col_pic, cx4, cy4)
          mvx0 = (r0 == 0 && col_zero) ? 0 : pmvx0
          mvy0 = (r0 == 0 && col_zero) ? 0 : pmvy0
          mvx1 = (r1 == 0 && col_zero) ? 0 : pmvx1
          mvy1 = (r1 == 0 && col_zero) ? 0 : pmvy1

          set_block_inter_state_dual(
            mx4 + bx, my4 + by, step, step,
            r0.to_i8, pid0, poc0, mvx0.to_i16, mvy0.to_i16,
            r1.to_i8, pid1, poc1, mvx1.to_i16, mvy1.to_i16,
            direct: true,
          )
          mc_bipred_partition(
            mb_x * 16, mb_y * 16, bx * 4, by * 4, step * 4, step * 4,
            r0, mvx0, mvy0, r1, mvx1, mvy1,
            direct_to_frame: direct_to_frame,
          )
          bx += step
        end
        by += step
      end
    end

    private def colocated_zero?(col_pic : RefFrame, cx4 : Int32, cy4 : Int32) : Bool
      return false if col_pic.long_term?
      return false if col_pic.mb_intra.empty?
      col_mb = (cy4 >> 2) * @mb_w + (cx4 >> 2)
      return false if col_pic.mb_intra[col_mb]
      idx = cy4 * (@mb_w * 4) + cx4
      cr0 = col_pic.ref_idx_l0[idx].to_i32
      if cr0 >= 0
        cr0 == 0 && col_pic.mv_l0_x[idx].to_i32.abs <= 1 && col_pic.mv_l0_y[idx].to_i32.abs <= 1
      else
        cr1 = col_pic.ref_idx_l1[idx].to_i32
        cr1 == 0 && col_pic.mv_l1_x[idx].to_i32.abs <= 1 && col_pic.mv_l1_y[idx].to_i32.abs <= 1
      end
    end

    private def derive_b_direct_temporal_sub(mb_x : Int32, mb_y : Int32, sx4 : Int32, sy4 : Int32, w4 : Int32, h4 : Int32, *, direct_to_frame : Bool) : Nil
      mx4 = mb_x * 4
      my4 = mb_y * 4
      col_pic = ref_frame_for_list(1, 0)
      step = @cur_direct_8x8_inference ? 2 : 1
      by = sy4
      while by < sy4 + h4
        bx = sx4
        while bx < sx4 + w4
          cx4 = @cur_direct_8x8_inference ? (mx4 + (bx < 2 ? 0 : 3)) : (mx4 + bx)
          cy4 = @cur_direct_8x8_inference ? (my4 + (by < 2 ? 0 : 3)) : (my4 + by)
          col_mb = (cy4 >> 2) * @mb_w + (cx4 >> 2)
          idx = cy4 * (@mb_w * 4) + cx4

          r0 = 0
          r1 = 0
          mvx0 = 0; mvy0 = 0
          mvx1 = 0; mvy1 = 0

          if !col_pic.mb_intra.empty? && !col_pic.mb_intra[col_mb]
            cr0 = col_pic.ref_idx_l0[idx].to_i32
            cr1 = col_pic.ref_idx_l1[idx].to_i32
            if cr0 >= 0 || cr1 >= 0
              if cr0 >= 0
                col_ref_poc = col_pic.ref_poc_l0[idx]
                mv_col_x = col_pic.mv_l0_x[idx].to_i32
                mv_col_y = col_pic.mv_l0_y[idx].to_i32
              else
                col_ref_poc = col_pic.ref_poc_l1[idx]
                mv_col_x = col_pic.mv_l1_x[idx].to_i32
                mv_col_y = col_pic.mv_l1_y[idx].to_i32
              end

              # Map col_ref_poc to current L0
              r0 = @ref_list_l0.index { |rf| rf.poc == col_ref_poc } || 0
              ref0_f = ref_frame_for_list(0, r0)
              if ref0_f.long_term? || col_pic.poc == ref0_f.poc
                mvx0 = mv_col_x
                mvy0 = mv_col_y
              else
                tb = (@cur_poc - ref0_f.poc).clamp(-128, 127)
                td = (col_pic.poc - ref0_f.poc).clamp(-128, 127)
                if td == 0
                  mvx0 = mv_col_x
                  mvy0 = mv_col_y
                else
                  tx = (16_384 + (td.abs >> 1)).tdiv(td)
                  dsf = ((tb * tx + 32) >> 6).clamp(-1024, 1023)
                  mvx0 = (dsf * mv_col_x + 128) >> 8
                  mvy0 = (dsf * mv_col_y + 128) >> 8
                  mvx1 = mvx0 - mv_col_x
                  mvy1 = mvy0 - mv_col_y
                end
              end
            end
          end

          ref0 = ref_frame_for_list(0, r0)
          ref1 = ref_frame_for_list(1, r1)
          set_block_inter_state_dual(
            mx4 + bx, my4 + by, step, step,
            r0.to_i8, ref0.pic_id, ref0.poc, mvx0.to_i16, mvy0.to_i16,
            r1.to_i8, ref1.pic_id, ref1.poc, mvx1.to_i16, mvy1.to_i16,
            direct: true,
          )
          mc_bipred_partition(
            mb_x * 16, mb_y * 16, bx * 4, by * 4, step * 4, step * 4,
            r0, mvx0, mvy0, r1, mvx1, mvy1,
            direct_to_frame: direct_to_frame,
          )
          bx += step
        end
        by += step
      end
    end
  end
end
