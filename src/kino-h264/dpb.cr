module Kino::H264
  # A single reconstructed reference picture stored in the Decoded Picture Buffer (DPB),
  # including its POC and colocated motion field for B-slice direct mode.
  class RefFrame
    getter y : Slice(UInt8)
    getter u : Slice(UInt8)
    getter v : Slice(UInt8)
    getter frame_num : Int32
    getter pic_id : Int32
    getter poc : Int32
    property pic_num : Int32
    property? long_term : Bool
    property long_term_frame_idx : Int32

    # Colocated motion field (per-4x4 block) for B-slice spatial/temporal direct mode.
    getter ref_idx_l0 : Slice(Int8)
    getter ref_idx_l1 : Slice(Int8)
    getter ref_poc_l0 : Slice(Int32)
    getter ref_poc_l1 : Slice(Int32)
    getter mv_l0_x : Slice(Int16)
    getter mv_l0_y : Slice(Int16)
    getter mv_l1_x : Slice(Int16)
    getter mv_l1_y : Slice(Int16)
    getter mb_intra : Slice(Bool)

    def initialize(
      @y : Slice(UInt8),
      @u : Slice(UInt8),
      @v : Slice(UInt8),
      @frame_num : Int32,
      @pic_id : Int32,
      @poc : Int32 = 0,
      @long_term : Bool = false,
      @long_term_frame_idx : Int32 = 0,
      @ref_idx_l0 : Slice(Int8) = Slice(Int8).empty,
      @ref_idx_l1 : Slice(Int8) = Slice(Int8).empty,
      @ref_poc_l0 : Slice(Int32) = Slice(Int32).empty,
      @ref_poc_l1 : Slice(Int32) = Slice(Int32).empty,
      @mv_l0_x : Slice(Int16) = Slice(Int16).empty,
      @mv_l0_y : Slice(Int16) = Slice(Int16).empty,
      @mv_l1_x : Slice(Int16) = Slice(Int16).empty,
      @mv_l1_y : Slice(Int16) = Slice(Int16).empty,
      @mb_intra : Slice(Bool) = Slice(Bool).empty,
    )
      @pic_num = @frame_num
    end
  end

  # ITU-T H.264 Section 8.2.1 / 8.2.4 / 8.2.5 Decoded Picture Buffer (DPB) with
  # POC derivation, sliding-window reference management, MMCO operations,
  # and P/B-slice L0 & L1 reference picture list construction.
  class DPB
    @refs = [] of RefFrame
    @max_long_term_frame_idx : Int32 = -1
    @next_pic_id : Int32 = 1

    # POC tracking state across frames.
    @prev_poc_msb : Int32 = 0
    @prev_poc_lsb : Int32 = 0
    @prev_frame_num : Int32 = 0
    @prev_frame_num_offset : Int32 = 0

    def clear : Nil
      @refs.clear
      @max_long_term_frame_idx = -1
      @prev_poc_msb = 0
      @prev_poc_lsb = 0
      @prev_frame_num = 0
      @prev_frame_num_offset = 0
    end

    def next_pic_id : Int32
      id = @next_pic_id
      @next_pic_id += 1
      id
    end

    # Computes Picture Order Count (POC) for the current frame (H.264 §8.2.1).
    def compute_poc(header : SliceHeader, sps : SPS) : Int32
      case sps.pic_order_cnt_type
      when 0
        if header.idr_pic_flag?
          @prev_poc_msb = 0
          @prev_poc_lsb = 0
          return 0
        end
        max_lsb = sps.max_pic_order_cnt_lsb
        lsb = header.pic_order_cnt_lsb
        msb = if lsb < @prev_poc_lsb && (@prev_poc_lsb - lsb) >= (max_lsb >> 1)
                @prev_poc_msb + max_lsb
              elsif lsb > @prev_poc_lsb && (lsb - @prev_poc_lsb) > (max_lsb >> 1)
                @prev_poc_msb - max_lsb
              else
                @prev_poc_msb
              end
        poc = msb + lsb
        if header.nal_ref_idc != 0
          if has_mmco5?(header)
            @prev_poc_msb = 0
            @prev_poc_lsb = poc
          else
            @prev_poc_msb = msb
            @prev_poc_lsb = lsb
          end
        end
        poc
      when 1
        max_fn = sps.max_frame_num
        fn_off = if header.idr_pic_flag?
                   0
                 elsif @prev_frame_num > header.frame_num
                   @prev_frame_num_offset + max_fn
                 else
                   @prev_frame_num_offset
                 end
        @prev_frame_num = header.frame_num
        @prev_frame_num_offset = has_mmco5?(header) ? 0 : fn_off

        cycle_len = sps.offset_for_ref_frame.size
        abs_fn = cycle_len > 0 ? (fn_off + header.frame_num) : 0
        abs_fn -= 1 if header.nal_ref_idc == 0 && abs_fn > 0

        expected_poc = 0
        if abs_fn > 0
          cycle_cnt = (abs_fn - 1) // cycle_len
          idx_in_cycle = (abs_fn - 1) % cycle_len
          cycle_sum = 0
          sps.offset_for_ref_frame.each { |v| cycle_sum += v }
          expected_poc = cycle_cnt * cycle_sum
          (idx_in_cycle + 1).times { |i| expected_poc += sps.offset_for_ref_frame[i] }
        end
        expected_poc += sps.offset_for_non_ref_pic if header.nal_ref_idc == 0
        expected_poc + header.delta_pic_order_cnt_0
      else # pic_order_cnt_type == 2
        max_fn = sps.max_frame_num
        fn_off = if header.idr_pic_flag?
                   0
                 elsif @prev_frame_num > header.frame_num
                   @prev_frame_num_offset + max_fn
                 else
                   @prev_frame_num_offset
                 end
        @prev_frame_num = header.frame_num
        @prev_frame_num_offset = has_mmco5?(header) ? 0 : fn_off
        if header.idr_pic_flag?
          0
        elsif header.nal_ref_idc == 0
          2 * (fn_off + header.frame_num) - 1
        else
          2 * (fn_off + header.frame_num)
        end
      end
    end

    # Builds Reference Picture List 0 for a P-slice (H.264 §8.2.4.2.1 & §8.2.4.3.1).
    def build_ref_list_l0(header : SliceHeader, sps : SPS) : Array(RefFrame)
      max_fn = sps.max_frame_num
      update_short_term_pic_nums(header.frame_num, max_fn)

      short_term = @refs.reject(&.long_term?).sort_by! { |ref| -ref.pic_num }
      long_term = @refs.select(&.long_term?).sort_by!(&.long_term_frame_idx)
      list = short_term + long_term

      apply_list_modifications(list, header.ref_pic_list_mods, header, max_fn) unless header.ref_pic_list_mods.empty?
      finalize_ref_list(list, header.num_ref_idx_l0_active)
    end

    # Builds Reference Picture Lists 0 and 1 for a B-slice (H.264 §8.2.4.2.3 & §8.2.4.3.1).
    def build_ref_lists_b(header : SliceHeader, sps : SPS, cur_poc : Int32) : Tuple(Array(RefFrame), Array(RefFrame))
      max_fn = sps.max_frame_num
      update_short_term_pic_nums(header.frame_num, max_fn)

      short_term = @refs.reject(&.long_term?)
      long_term = @refs.select(&.long_term?).sort_by!(&.long_term_frame_idx)

      # L0: POC < cur_poc (descending), then POC >= cur_poc (ascending), then long-term.
      st_past = short_term.select { |r| r.poc < cur_poc }.sort_by! { |r| -r.poc }
      st_future = short_term.select { |r| r.poc >= cur_poc }.sort_by!(&.poc)
      l0 = st_past + st_future + long_term

      # L1: POC > cur_poc (ascending), then POC <= cur_poc (descending), then long-term.
      st_fut1 = short_term.select { |r| r.poc > cur_poc }.sort_by!(&.poc)
      st_past1 = short_term.select { |r| r.poc <= cur_poc }.sort_by! { |r| -r.poc }
      l1 = st_fut1 + st_past1 + long_term

      # Per H.264 §8.2.4.2.3: if L1 has >1 entries and is identical to L0, swap L1[0] and L1[1].
      if l1.size > 1 && l1.size == l0.size
        identical = true
        l1.size.times do |i|
          if l1[i].pic_id != l0[i].pic_id
            identical = false
            break
          end
        end
        if identical
          l1[0], l1[1] = l1[1], l1[0]
        end
      end

      apply_list_modifications(l0, header.ref_pic_list_mods, header, max_fn) unless header.ref_pic_list_mods.empty?
      apply_list_modifications(l1, header.ref_pic_list_mods_l1, header, max_fn) unless header.ref_pic_list_mods_l1.empty?

      {finalize_ref_list(l0, header.num_ref_idx_l0_active), finalize_ref_list(l1, header.num_ref_idx_l1_active)}
    end

    # Stores a completed reference frame and updates reference markings (H.264 §8.2.5).
    def store_reference(
      y : Slice(UInt8),
      u : Slice(UInt8),
      v : Slice(UInt8),
      header : SliceHeader,
      sps : SPS,
      pic_id : Int32,
      poc : Int32 = 0,
      ref_idx_l0 : Slice(Int8) = Slice(Int8).empty,
      ref_idx_l1 : Slice(Int8) = Slice(Int8).empty,
      ref_poc_l0 : Slice(Int32) = Slice(Int32).empty,
      ref_poc_l1 : Slice(Int32) = Slice(Int32).empty,
      mv_l0_x : Slice(Int16) = Slice(Int16).empty,
      mv_l0_y : Slice(Int16) = Slice(Int16).empty,
      mv_l1_x : Slice(Int16) = Slice(Int16).empty,
      mv_l1_y : Slice(Int16) = Slice(Int16).empty,
      mb_intra : Slice(Bool) = Slice(Bool).empty,
    ) : Nil
      return if header.nal_ref_idc == 0

      if header.idr_pic_flag?
        @refs.clear
        @max_long_term_frame_idx = -1
        if header.long_term_reference_flag?
          @max_long_term_frame_idx = 0
          @refs << RefFrame.new(
            y.dup, u.dup, v.dup, header.frame_num, pic_id, poc,
            long_term: true, long_term_frame_idx: 0,
            ref_idx_l0: ref_idx_l0.dup, ref_idx_l1: ref_idx_l1.dup,
            ref_poc_l0: ref_poc_l0.dup, ref_poc_l1: ref_poc_l1.dup,
            mv_l0_x: mv_l0_x.dup, mv_l0_y: mv_l0_y.dup,
            mv_l1_x: mv_l1_x.dup, mv_l1_y: mv_l1_y.dup,
            mb_intra: mb_intra.dup,
          )
        elsif sps.max_num_ref_frames > 0
          @refs << RefFrame.new(
            y.dup, u.dup, v.dup, header.frame_num, pic_id, poc,
            ref_idx_l0: ref_idx_l0.dup, ref_idx_l1: ref_idx_l1.dup,
            ref_poc_l0: ref_poc_l0.dup, ref_poc_l1: ref_poc_l1.dup,
            mv_l0_x: mv_l0_x.dup, mv_l0_y: mv_l0_y.dup,
            mv_l1_x: mv_l1_x.dup, mv_l1_y: mv_l1_y.dup,
            mb_intra: mb_intra.dup,
          )
        end
        return
      end

      mark_current_as_lt : Int32? = nil
      if header.adaptive_ref_pic_marking_mode_flag?
        mark_current_as_lt = apply_mmco(header, sps)
      else
        apply_sliding_window(header.frame_num, sps)
      end

      return if sps.max_num_ref_frames <= 0 && mark_current_as_lt.nil?

      if lt_idx = mark_current_as_lt
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == lt_idx }
        @refs << RefFrame.new(
          y.dup, u.dup, v.dup, header.frame_num, pic_id, poc,
          long_term: true, long_term_frame_idx: lt_idx,
          ref_idx_l0: ref_idx_l0.dup, ref_idx_l1: ref_idx_l1.dup,
          ref_poc_l0: ref_poc_l0.dup, ref_poc_l1: ref_poc_l1.dup,
          mv_l0_x: mv_l0_x.dup, mv_l0_y: mv_l0_y.dup,
          mv_l1_x: mv_l1_x.dup, mv_l1_y: mv_l1_y.dup,
          mb_intra: mb_intra.dup,
        )
      else
        @refs << RefFrame.new(
          y.dup, u.dup, v.dup, header.frame_num, pic_id, poc,
          ref_idx_l0: ref_idx_l0.dup, ref_idx_l1: ref_idx_l1.dup,
          ref_poc_l0: ref_poc_l0.dup, ref_poc_l1: ref_poc_l1.dup,
          mv_l0_x: mv_l0_x.dup, mv_l0_y: mv_l0_y.dup,
          mv_l1_x: mv_l1_x.dup, mv_l1_y: mv_l1_y.dup,
          mb_intra: mb_intra.dup,
        )
      end
    end

    private def has_mmco5?(header : SliceHeader) : Bool
      header.mmco_ops.any? { |op| op.op == 5 }
    end

    private def update_short_term_pic_nums(cur_fn : Int32, max_fn : Int32) : Nil
      @refs.each do |ref|
        next if ref.long_term?
        ref.pic_num = ref.frame_num > cur_fn ? (ref.frame_num - max_fn) : ref.frame_num
      end
    end

    private def finalize_ref_list(list : Array(RefFrame), active : Int32) : Array(RefFrame)
      if list.size > active
        list.truncate(0, active)
      elsif !list.empty?
        while list.size < active
          list << list.last
        end
      end
      list
    end

    private def apply_list_modifications(
      list : Array(RefFrame),
      mods : Array(RefPicListMod),
      header : SliceHeader,
      max_fn : Int32,
    ) : Nil
      pic_num_pred = header.frame_num
      ref_idx = 0
      mods.each do |mod|
        target = case mod.idc
                 when 0, 1
                   pic_num_pred, pic_num = step_pic_num(pic_num_pred, mod.idc, mod.value + 1, header.frame_num, max_fn)
                   @refs.find { |ref| !ref.long_term? && ref.pic_num == pic_num }
                 when 2
                   @refs.find { |ref| ref.long_term? && ref.long_term_frame_idx == mod.value }
                 end
        next unless target
        insert_pos = ref_idx < list.size ? ref_idx : list.size
        list.insert(insert_pos, target)
        # Per H.264 §8.2.4.3.1: only remove duplicates strictly AFTER insert_pos
        # so the same reference picture can intentionally appear multiple times
        # (e.g., x264 weighted-P duplicate ref entries).
        j = insert_pos + 1
        while j < list.size
          if list[j].pic_id == target.pic_id
            list.delete_at(j)
            break
          end
          j += 1
        end
        ref_idx += 1
      end
    end

    private def step_pic_num(pred : Int32, idc : Int32, diff : Int32, cur_fn : Int32, max_fn : Int32) : Tuple(Int32, Int32)
      no_wrap = if idc == 0
                  val = pred - diff
                  val < 0 ? val + max_fn : val
                else
                  val = pred + diff
                  val >= max_fn ? val - max_fn : val
                end
      pic_num = no_wrap > cur_fn ? (no_wrap - max_fn) : no_wrap
      {no_wrap, pic_num}
    end

    private def apply_sliding_window(cur_fn : Int32, sps : SPS) : Nil
      max_refs = sps.max_num_ref_frames
      return if max_refs <= 0
      max_fn = sps.max_frame_num
      while @refs.size >= max_refs
        oldest = @refs.reject(&.long_term?).min_by? do |ref|
          ref.frame_num > cur_fn ? (ref.frame_num - max_fn) : ref.frame_num
        end
        break unless oldest
        @refs.delete(oldest)
      end
    end

    private def apply_mmco(header : SliceHeader, sps : SPS) : Int32?
      cur_fn = header.frame_num
      max_fn = sps.max_frame_num
      update_short_term_pic_nums(cur_fn, max_fn)

      mark_current_lt : Int32? = nil
      header.mmco_ops.each do |op|
        if op.op == 6
          mark_current_lt = op.arg1
        else
          exec_mmco_op(op, cur_fn)
        end
      end
      mark_current_lt
    end

    private def exec_mmco_op(op : MmcoOp, cur_fn : Int32) : Nil
      case op.op
      when 1
        pic_num = cur_fn - (op.arg1 + 1)
        @refs.reject! { |ref| !ref.long_term? && ref.pic_num == pic_num }
      when 2
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == op.arg1 }
      when 3
        convert_short_to_long_term(cur_fn - (op.arg1 + 1), op.arg2)
      when 4
        @max_long_term_frame_idx = op.arg1 - 1
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx > @max_long_term_frame_idx }
      when 5
        @refs.clear
        @max_long_term_frame_idx = -1
      end
    end

    private def convert_short_to_long_term(pic_num : Int32, lt_idx : Int32) : Nil
      @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == lt_idx }
      if target = @refs.find { |ref| !ref.long_term? && ref.pic_num == pic_num }
        target.long_term = true
        target.long_term_frame_idx = lt_idx
      end
    end
  end
end
