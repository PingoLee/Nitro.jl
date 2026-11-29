# 1.15.0-DEV.974 419aba7972
--- LLVM IR of Base.Partr.multiq_size(Int8,)
; Function Signature: multiq_size(Int8)
define swiftcc i32 @julia_multiq_size_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, i8 signext %"tpid::Int8") local_unnamed_addr #0 !dbg !4 {
top:
  %gcframe12 = alloca [8 x ptr], align 16
  %0 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 16
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 16 dereferenceable(48) %0, i8 0, i64 48, i1 false), !tbaa !15
  store i64 24, ptr %gcframe12, align 16, !tbaa !15
  %frame.prev = getelementptr inbounds nuw i8, ptr %gcframe12, i64 8
  %task.gcstack = load ptr, ptr %pgcstack_arg, align 8
  store ptr %task.gcstack, ptr %frame.prev, align 8, !tbaa !15
  store ptr %gcframe12, ptr %pgcstack_arg, align 8
  %exception_handler = alloca [35 x i64], align 16
  %current_task = getelementptr inbounds i8, ptr %pgcstack_arg, i64 -192
  %ptls_field = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24
  %ptls_load = load ptr, ptr %ptls_field, align 8, !tbaa !15
  %safepoint_addr = getelementptr inbounds nuw i8, ptr %ptls_load, i64 16
  %safepoint = load atomic ptr, ptr %safepoint_addr monotonic, align 8, !tbaa !19, !invariant.load !10
  fence syncscope("singlethread") seq_cst
  %1 = load volatile i64, ptr %safepoint, align 8
  fence syncscope("singlethread") seq_cst
    #dbg_value(i8 %"tpid::Int8", !14, !DIExpression(), !21)
  %pointerref = load ptr, ptr @jl_n_threads_per_pool.found.jit, align 1024, !dbg !22, !tbaa !31, !alias.scope !33, !noalias !39
  %2 = sext i8 %"tpid::Int8" to i64, !dbg !41
  %3 = add nsw i64 %2, 1, !dbg !47
  %4 = getelementptr inbounds [4 x i8], ptr %pointerref, i64 %2, !dbg !51
  %pointerref1 = load i32, ptr %4, align 1, !dbg !51, !tbaa !31, !alias.scope !33, !noalias !39
  %5 = sext i32 %pointerref1 to i64, !dbg !52
  %6 = zext i32 %pointerref1 to i64, !dbg !57
  %.not = icmp eq i64 %5, %6, !dbg !63
  br i1 %.not, label %L17, label %L13, !dbg !64

L13:                                              ; preds = %top
  %"jl_sym#trunc#0183" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !65, !tbaa !19, !invariant.load !10, !nonnull !10
  %7 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !65, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0183", ptr nonnull %7, i64 signext %5) #5, !dbg !65, !julia.reset_safe !10
  unreachable, !dbg !65

L17:                                              ; preds = %top
  %. = call i32 @llvm.umax.i32(i32 %pointerref1, i32 1), !dbg !68
  %"jl_global#0" = load ptr, ptr @"jl_global#0", align 8, !dbg !69, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !77, !align !78
  %.size_ptr = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 16, !dbg !69
  %.size.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !69, !tbaa !79, !alias.scope !83, !noalias !84
  %.not196 = icmp ugt i64 %.size.0.copyload, %2, !dbg !85
  br i1 %.not196, label %L37, label %L34, !dbg !86

L34:                                              ; preds = %L17
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !87, !julia.reset_safe !10
  unreachable, !dbg !87

L37:                                              ; preds = %L17
  %memoryref_data = load ptr, ptr %"jl_global#0", align 8, !dbg !88, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %8 = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 8, !dbg !88
  %memoryref_byteoffset = shl nsw i64 %2, 3, !dbg !93
  %memoryref_data3 = getelementptr inbounds i8, ptr %memoryref_data, i64 %memoryref_byteoffset, !dbg !94
  %9 = load atomic ptr, ptr %memoryref_data3 unordered, align 8, !dbg !94, !tbaa !95, !alias.scope !97, !noalias !98, !dereferenceable_or_null !77, !align !78
  %jl_undefref_exception = load ptr, ptr @jl_undefref_exception, align 8, !dbg !94, !tbaa !19, !invariant.load !10, !nonnull !10
  %.not197 = icmp eq ptr %9, null, !dbg !94
  br i1 %.not197, label %fail, label %pass, !dbg !94

L48:                                              ; preds = %pass
  %"jl_sym#trunc#0178" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !99, !tbaa !19, !invariant.load !10, !nonnull !10
  %10 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !99, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0178", ptr nonnull %10, i64 signext %.size5.0.copyload) #5, !dbg !99, !julia.reset_safe !10
  unreachable, !dbg !99

L52:                                              ; preds = %pass
  %11 = trunc nuw i64 %.size5.0.copyload to i32, !dbg !103
  %12 = shl i32 %., 1, !dbg !104
  %.not198 = icmp ugt i32 %12, %11, !dbg !107
  br i1 %.not198, label %L58, label %common.ret, !dbg !109

common.ret:                                       ; preds = %L305, %L313, %L52
  %common.ret.op = phi i32 [ %11, %L52 ], [ %spec.select, %L313 ], [ %spec.select, %L305 ]
  %frame.prev300 = load ptr, ptr %frame.prev, align 8, !tbaa !15
  store ptr %frame.prev300, ptr %pgcstack_arg, align 8, !tbaa !15
  ret i32 %common.ret.op, !dbg !110

L58:                                              ; preds = %L52
  %"jl_global#1" = load ptr, ptr @"jl_global#1", align 8, !dbg !111, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !77, !align !78
  %.size_ptr7 = getelementptr inbounds nuw i8, ptr %"jl_global#1", i64 16, !dbg !111
  %.size8.0.copyload = load i64, ptr %.size_ptr7, align 8, !dbg !111, !tbaa !79, !alias.scope !83, !noalias !84
  %.not199 = icmp ugt i64 %.size8.0.copyload, %2, !dbg !119
  br i1 %.not199, label %L69, label %L66, !dbg !120

L66:                                              ; preds = %L58
  call swiftcc void @j__throw_boundserror_indices_2(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#1", i64 signext %3) #5, !dbg !121, !julia.reset_safe !10
  unreachable, !dbg !121

L69:                                              ; preds = %L58
  %memoryref_data12 = load ptr, ptr %"jl_global#1", align 8, !dbg !122, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_data18 = getelementptr inbounds i8, ptr %memoryref_data12, i64 %memoryref_byteoffset, !dbg !123
  %13 = load atomic ptr, ptr %memoryref_data18 unordered, align 8, !dbg !123, !tbaa !95, !alias.scope !97, !noalias !98, !dereferenceable_or_null !78, !align !78
  %.not200 = icmp eq ptr %13, null, !dbg !123
  br i1 %.not200, label %fail20, label %pass21, !dbg !123

L86:                                              ; preds = %try
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !124, !julia.reset_safe !10
  unreachable, !dbg !124

L89:                                              ; preds = %try
  %memoryref_data31 = load ptr, ptr %"jl_global#0", align 8, !dbg !129, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_data37 = getelementptr inbounds i8, ptr %memoryref_data31, i64 %memoryref_byteoffset, !dbg !130
  %14 = load atomic ptr, ptr %memoryref_data37 unordered, align 8, !dbg !130, !tbaa !95, !alias.scope !97, !noalias !98, !dereferenceable_or_null !77, !align !78
  %.not203 = icmp eq ptr %14, null, !dbg !130
  br i1 %.not203, label %fail39, label %pass40, !dbg !130

L100:                                             ; preds = %pass40
  %"jl_sym#trunc#0155" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10
  %15 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0155", ptr nonnull %15, i64 signext %.size42.0.copyload) #5, !dbg !131, !julia.reset_safe !10
  unreachable, !dbg !131

L104:                                             ; preds = %pass40
  %pointerref48 = load ptr, ptr @jl_n_threads_per_pool.found46.jit, align 1024, !dbg !135, !tbaa !31, !alias.scope !33, !noalias !39
  %16 = getelementptr inbounds [4 x i8], ptr %pointerref48, i64 %2, !dbg !139
  %pointerref50 = load i32, ptr %16, align 1, !dbg !139, !tbaa !31, !alias.scope !33, !noalias !39
  %17 = sext i32 %pointerref50 to i64, !dbg !141
  %18 = zext i32 %pointerref50 to i64, !dbg !143
  %.not204 = icmp eq i64 %17, %18, !dbg !146
  br i1 %.not204, label %L120, label %L116, !dbg !147

L116:                                             ; preds = %L104
  %"jl_sym#trunc#0" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10
  %19 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0", ptr nonnull %19, i64 signext %17) #5, !dbg !148, !julia.reset_safe !10
  unreachable, !dbg !148

L120:                                             ; preds = %L104
  %.185 = call i32 @llvm.umax.i32(i32 %pointerref50, i32 1), !dbg !149
  %20 = shl i32 %.185, 1, !dbg !150
  %.not206.not.not = icmp ugt i32 %20, %42, !dbg !152
  br i1 %.not206.not.not, label %L130, label %L296, !dbg !153

L130:                                             ; preds = %L120
  %21 = add i32 %20, %42, !dbg !154
  %22 = zext i32 %21 to i64, !dbg !156
  %memorynew_empty = icmp eq i32 %21, 0, !dbg !172
  br i1 %memorynew_empty, label %emptymem, label %pass64, !dbg !172

L146:                                             ; preds = %retval
  br i1 %memorynew_empty, label %L161, label %L154, !dbg !177

L154:                                             ; preds = %L146
  %.not211 = icmp samesign ugt i64 %.size42.0.copyload, %22, !dbg !187
  %gc_slot_addr_4242 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  br i1 %.not211, label %L163, label %L207, !dbg !189

L161:                                             ; preds = %L146
  store ptr null, ptr %gc_slot_addr_3253, align 8, !dbg !190
  store ptr null, ptr %gc_slot_addr_5252, align 8, !dbg !190
  %gc_slot_addr_4 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4, align 16
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext 1) #5, !dbg !190, !julia.reset_safe !10
  unreachable, !dbg !190

L163:                                             ; preds = %L154
  %23 = add nuw nsw i64 %22, 1, !dbg !191
  store ptr null, ptr %gc_slot_addr_3253, align 8, !dbg !192
  store ptr null, ptr %gc_slot_addr_5252, align 8, !dbg !192
  store ptr %"new::Array", ptr %gc_slot_addr_4242, align 16
  call swiftcc void @j_throw_boundserror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %23) #5, !dbg !192, !julia.reset_safe !10
  unreachable, !dbg !192

L207:                                             ; preds = %L154
  %24 = getelementptr inbounds nuw i8, ptr %14, i64 8, !dbg !193
  %memoryref_mem140 = load ptr, ptr %24, align 8, !dbg !193, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_data139 = load ptr, ptr %14, align 8, !dbg !193, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  store ptr %"new::Array", ptr %gc_slot_addr_4242, align 16
  %gc_slot_addr_2 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %memoryref_mem140, ptr %gc_slot_addr_2, align 16
  call void @jlplt_jl_genericmemory_copyto_0_got.jit(ptr nonnull %47, ptr nonnull %memory_data, ptr %memoryref_mem140, ptr %memoryref_data139, i64 %.size42.0.copyload), !dbg !194
  %.size71.0.copyload.pre = load i64, ptr %.size_ptr41, align 8, !dbg !198, !tbaa !79, !alias.scope !83, !noalias !84
  br label %L218, !dbg !200

L218:                                             ; preds = %L207, %retval
  %.size71.0.copyload = phi i64 [ %.size71.0.copyload.pre, %L207 ], [ 0, %retval ], !dbg !198
  %25 = add i64 %.size71.0.copyload, 1, !dbg !201
  %.not212 = icmp sgt i64 %25, %22, !dbg !202
  %value_phi72 = select i1 %.not212, i64 %.size71.0.copyload, i64 %22, !dbg !214
  %.not213 = icmp slt i64 %value_phi72, %25, !dbg !215
  br i1 %.not213, label %L278, label %L240.preheader, !dbg !223

L240.preheader:                                   ; preds = %L218
  %"+Main.Base.Threads.SpinLock#0" = load ptr, ptr @"+Main.Base.Threads.SpinLock#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.GenericMemory#1" = load ptr, ptr @"+Core.GenericMemory#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.Array#1" = load ptr, ptr @"+Core.Array#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Main.Base.Partr.taskheap#0" = load ptr, ptr @"+Main.Base.Partr.taskheap#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"new::Array.size.0.copyload.pre" = load i64, ptr %"new::Array.size_ptr", align 8, !dbg !224, !tbaa !79, !alias.scope !83, !noalias !84
  br label %L240, !dbg !232

L240:                                             ; preds = %L240.preheader, %33
  %value_phi76 = phi i64 [ %34, %33 ], [ %25, %L240.preheader ]
  %gc_slot_addr_4244 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4244, align 16
  %ptls_load267 = load ptr, ptr %ptls_field291, align 8, !dbg !233, !tbaa !15
  %26 = ptrtoint ptr %"+Main.Base.Threads.SpinLock#0" to i64, !dbg !233
  %"new::SpinLock" = call noalias nonnull align 8 dereferenceable(8) ptr @ijl_gc_small_alloc(ptr %ptls_load267, i32 552, i32 16, i64 %26) #11, !dbg !233
  store i64 0, ptr %"new::SpinLock", align 8, !dbg !233, !tbaa !238, !alias.scope !91, !noalias !92
  store ptr %"new::SpinLock", ptr %gc_slot_addr_3253, align 8
  %"Memory{Task}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load267, i64 2048, ptr nonnull %"+Core.GenericMemory#1") #11, !dbg !240
  %27 = getelementptr inbounds nuw i8, ptr %"Memory{Task}[]", i64 8, !dbg !240
  %28 = load ptr, ptr %27, align 8, !dbg !240
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(2048) %28, i8 0, i64 2048, i1 false), !dbg !240
  store i64 256, ptr %"Memory{Task}[]", align 16, !dbg !240, !tbaa !242, !alias.scope !245, !noalias !246
  %memory_data81 = load ptr, ptr %27, align 8, !dbg !247, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !78
  %gc_slot_addr_2246 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %"Memory{Task}[]", ptr %gc_slot_addr_2246, align 16
  %ptls_load273 = load ptr, ptr %ptls_field291, align 8, !dbg !252, !tbaa !15
  %29 = ptrtoint ptr %"+Core.Array#1" to i64, !dbg !252
  %"new::Array85" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load273, i32 600, i32 32, i64 %29) #11, !dbg !252
  store ptr %memory_data81, ptr %"new::Array85", align 8, !dbg !252, !tbaa !89, !alias.scope !91, !noalias !92
  %.repack214 = getelementptr inbounds nuw i8, ptr %"new::Array85", i64 8, !dbg !252
  store ptr %"Memory{Task}[]", ptr %.repack214, align 8, !dbg !252, !tbaa !89, !alias.scope !91, !noalias !92
  %"new::Array85.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array85", i64 16, !dbg !252
  store i64 256, ptr %"new::Array85.size_ptr", align 8, !dbg !252, !tbaa !79, !alias.scope !91, !noalias !92
  store ptr %"new::Array85", ptr %gc_slot_addr_2246, align 16
  %30 = ptrtoint ptr %"+Main.Base.Partr.taskheap#0" to i64, !dbg !253
  %"new::taskheap" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load273, i32 600, i32 32, i64 %30) #11, !dbg !253
  store ptr null, ptr %"new::taskheap", align 8, !dbg !253
  %31 = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 8, !dbg !253
  store ptr null, ptr %31, align 8, !dbg !253
  store atomic ptr %"new::SpinLock", ptr %"new::taskheap" release, align 8, !dbg !253, !tbaa !238, !alias.scope !245, !noalias !246
  store atomic ptr %"new::Array85", ptr %31 release, align 8, !dbg !253, !tbaa !238, !alias.scope !245, !noalias !246
  %"new::taskheap.ntasks_ptr" = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 16, !dbg !253
  store i32 0, ptr %"new::taskheap.ntasks_ptr", align 8, !dbg !253, !tbaa !238, !alias.scope !91, !noalias !92
  %"new::taskheap.priority_ptr" = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 20, !dbg !253
  store i16 -1, ptr %"new::taskheap.priority_ptr", align 4, !dbg !253, !tbaa !238, !alias.scope !91, !noalias !92
  %32 = add i64 %value_phi76, -1, !dbg !254
  %.not216 = icmp ult i64 %32, %"new::Array.size.0.copyload.pre", !dbg !255
  br i1 %.not216, label %L260, label %L257, !dbg !232

L257:                                             ; preds = %L240
  store ptr null, ptr %gc_slot_addr_2246, align 16, !dbg !256
  store ptr null, ptr %gc_slot_addr_3253, align 8, !dbg !256
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %value_phi76) #5, !dbg !256, !julia.reset_safe !10
  unreachable, !dbg !256

L260:                                             ; preds = %L240
  %memoryref_data89 = load ptr, ptr %"new::Array", align 8, !dbg !257, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_mem97 = load ptr, ptr %.repack207, align 8, !dbg !257, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_byteoffset92 = shl i64 %32, 3, !dbg !261
  %memoryref_data96 = getelementptr inbounds i8, ptr %memoryref_data89, i64 %memoryref_byteoffset92, !dbg !262
  %memoryref_mem97.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem97, i64 -8, !dbg !262
  %memoryref_mem97.tag = load atomic volatile i64, ptr %memoryref_mem97.tag_addr unordered, align 8, !dbg !262, !tbaa !263, !range !265
  %parent_bits = and i64 %memoryref_mem97.tag, 3, !dbg !262
  %parent_old_marked = icmp eq i64 %parent_bits, 3, !dbg !262
  br i1 %parent_old_marked, label %may_trigger_wb, label %33, !dbg !262

may_trigger_wb:                                   ; preds = %L260
  %parent_threshold = and i64 %memoryref_mem97.tag, 4, !dbg !262
  %"new::taskheap.tag_addr" = getelementptr inbounds i8, ptr %"new::taskheap", i64 -8, !dbg !262
  %"new::taskheap.tag" = load atomic volatile i64, ptr %"new::taskheap.tag_addr" unordered, align 8, !dbg !262, !tbaa !263, !range !265
  %child_level = and i64 %"new::taskheap.tag", 9, !dbg !262
  %should_trigger_wb.not = icmp samesign ugt i64 %child_level, %parent_threshold, !dbg !262
  br i1 %should_trigger_wb.not, label %33, label %trigger_wb, !dbg !262, !prof !266

trigger_wb:                                       ; preds = %may_trigger_wb
  call void @ijl_gc_queue_root(ptr %memoryref_mem97), !dbg !262
  br label %33, !dbg !262

33:                                               ; preds = %trigger_wb, %may_trigger_wb, %L260
  store atomic ptr %"new::taskheap", ptr %memoryref_data96 release, align 8, !dbg !262, !tbaa !95, !alias.scope !97, !noalias !98
  %.not217 = icmp eq i64 %value_phi76, %value_phi72, !dbg !267
  %34 = add i64 %value_phi76, 1, !dbg !272
  br i1 %.not217, label %L278, label %L240, !dbg !273

L278:                                             ; preds = %33, %L218
  %.size103.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !274, !tbaa !79, !alias.scope !83, !noalias !84
  %.not218 = icmp ugt i64 %.size103.0.copyload, %2, !dbg !280
  br i1 %.not218, label %L289, label %L286, !dbg !281

L286:                                             ; preds = %L278
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !282, !julia.reset_safe !10
  unreachable, !dbg !282

L289:                                             ; preds = %L278
  %memoryref_data107 = load ptr, ptr %"jl_global#0", align 8, !dbg !283, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_mem115 = load ptr, ptr %8, align 8, !dbg !283, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_data114 = getelementptr inbounds i8, ptr %memoryref_data107, i64 %memoryref_byteoffset, !dbg !285
  %memoryref_mem115.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem115, i64 -8, !dbg !285
  %memoryref_mem115.tag = load atomic volatile i64, ptr %memoryref_mem115.tag_addr unordered, align 8, !dbg !285, !tbaa !263, !range !265
  %parent_bits293 = and i64 %memoryref_mem115.tag, 3, !dbg !285
  %parent_old_marked294 = icmp eq i64 %parent_bits293, 3, !dbg !285
  br i1 %parent_old_marked294, label %may_trigger_wb295, label %35, !dbg !285

may_trigger_wb295:                                ; preds = %L289
  %parent_threshold296 = and i64 %memoryref_mem115.tag, 4, !dbg !285
  %"new::Array.tag_addr" = getelementptr inbounds i8, ptr %"new::Array", i64 -8, !dbg !285
  %"new::Array.tag" = load atomic volatile i64, ptr %"new::Array.tag_addr" unordered, align 8, !dbg !285, !tbaa !263, !range !265
  %child_level297 = and i64 %"new::Array.tag", 9, !dbg !285
  %should_trigger_wb298.not = icmp samesign ugt i64 %child_level297, %parent_threshold296, !dbg !285
  br i1 %should_trigger_wb298.not, label %35, label %trigger_wb299, !dbg !285, !prof !266

trigger_wb299:                                    ; preds = %may_trigger_wb295
  call void @ijl_gc_queue_root(ptr %memoryref_mem115), !dbg !285
  br label %35, !dbg !285

35:                                               ; preds = %trigger_wb299, %may_trigger_wb295, %L289
  store atomic ptr %"new::Array", ptr %memoryref_data114 release, align 8, !dbg !285, !tbaa !95, !alias.scope !97, !noalias !98
  br label %L296, !dbg !286

L296:                                             ; preds = %L120, %35
  %spec.select = phi i32 [ %21, %35 ], [ %42, %L120 ]
  call void @ijl_pop_handler_noexcept(ptr nonnull %current_task, i32 1), !dbg !128
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !128
  store volatile ptr null, ptr %0, align 16, !dbg !128
  %swap_atomicrmw = atomicrmw xchg ptr %13, i64 0 release, align 8, !dbg !287, !tbaa !238, !alias.scope !91, !noalias !92
  %.not219 = icmp eq i64 %swap_atomicrmw, 0, !dbg !292
  br i1 %.not219, label %L303, label %L305, !dbg !293

L303:                                             ; preds = %L296
  %"jl_global#2" = load ptr, ptr @"jl_global#2", align 8, !dbg !294, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2") #5, !dbg !294, !julia.reset_safe !10
  unreachable, !dbg !294

L305:                                             ; preds = %L296
  %ptls_load59 = load ptr, ptr %ptls_field, align 8, !dbg !295, !tbaa !15
  %finalizers_inhibited_ptr = getelementptr inbounds nuw i8, ptr %ptls_load59, i64 136, !dbg !295
  %finalizers_inhibited = load i32, ptr %finalizers_inhibited_ptr, align 4, !dbg !295
  %finalizers_inhibited_dec = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited, i32 1), !dbg !295
  store i32 %finalizers_inhibited_dec, ptr %finalizers_inhibited_ptr, align 4, !dbg !295
  %atomic_pointerref = load atomic i32, ptr @jl_gc_have_pending_finalizers.found.jit monotonic, align 8, !dbg !299, !tbaa !31, !alias.scope !33, !noalias !39
  %36 = icmp eq i32 %atomic_pointerref, 0, !dbg !301
  br i1 %36, label %common.ret, label %L313, !dbg !305

L313:                                             ; preds = %L305
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !306
  br label %common.ret, !dbg !307

L327:                                             ; preds = %catch_enter
  %"jl_global#2161" = load ptr, ptr @"jl_global#2", align 8, !dbg !308, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2161") #5, !dbg !308, !julia.reset_safe !10
  unreachable, !dbg !308

L329:                                             ; preds = %catch_enter
  %ptls_load165 = load ptr, ptr %ptls_field, align 8, !dbg !309, !tbaa !15
  %finalizers_inhibited_ptr166 = getelementptr inbounds nuw i8, ptr %ptls_load165, i64 136, !dbg !309
  %finalizers_inhibited167 = load i32, ptr %finalizers_inhibited_ptr166, align 4, !dbg !309
  %finalizers_inhibited_dec168 = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited167, i32 1), !dbg !309
  store i32 %finalizers_inhibited_dec168, ptr %finalizers_inhibited_ptr166, align 4, !dbg !309
  %atomic_pointerref173 = load atomic i32, ptr @jl_gc_have_pending_finalizers.found171.jit monotonic, align 8, !dbg !310, !tbaa !31, !alias.scope !33, !noalias !39
  %37 = icmp eq i32 %atomic_pointerref173, 0, !dbg !311
  br i1 %37, label %L342, label %L337, !dbg !312

L337:                                             ; preds = %L329
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !313
  br label %L342, !dbg !314

L342:                                             ; preds = %L337, %L329
  call swiftcc void @j_rethrow_0(ptr nonnull swiftself "gcstack" %pgcstack_arg) #5, !dbg !315
  unreachable, !dbg !315

fail:                                             ; preds = %L37
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !94
  unreachable, !dbg !94

pass:                                             ; preds = %L37
  %.size_ptr4 = getelementptr inbounds nuw i8, ptr %9, i64 16, !dbg !316
  %.size5.0.copyload = load i64, ptr %.size_ptr4, align 8, !dbg !316, !tbaa !79, !alias.scope !83, !noalias !84
  %38 = icmp ugt i64 %.size5.0.copyload, 4294967295, !dbg !317
  br i1 %38, label %L48, label %L52, !dbg !318

fail20:                                           ; preds = %L69
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !123
  unreachable, !dbg !123

pass21:                                           ; preds = %L69
  %gc_slot_addr_1 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 24
  store ptr %13, ptr %gc_slot_addr_1, align 8
  call swiftcc void @j_lock_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %13), !dbg !319
  store volatile ptr %13, ptr %0, align 16, !dbg !320
  call void @llvm.lifetime.start.p0(ptr nonnull %exception_handler), !dbg !321
  call void @ijl_enter_handler(ptr nonnull %current_task, ptr nonnull %exception_handler), !dbg !321
  %39 = call i32 @__sigsetjmp(ptr nonnull %exception_handler, i32 0) #8, !dbg !321
  %40 = icmp eq i32 %39, 0, !dbg !321
  br i1 %40, label %try, label %catch_enter, !dbg !321

try:                                              ; preds = %pass21
  %41 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 40, !dbg !321
  store ptr %exception_handler, ptr %41, align 8, !dbg !321
  %.size27.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !322, !tbaa !79, !alias.scope !83, !noalias !84
  %.not202 = icmp ugt i64 %.size27.0.copyload, %2, !dbg !325
  br i1 %.not202, label %L89, label %L86, !dbg !326

catch_enter:                                      ; preds = %pass21
  call void @ijl_pop_handler(ptr nonnull %current_task, i32 1), !dbg !321
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !321
  %phic.0.phic.0.phic.0.phic.0. = load volatile ptr, ptr %0, align 16, !dbg !327, !nonnull !10, !dereferenceable !78, !align !78
  store volatile ptr null, ptr %0, align 16, !dbg !327
  %swap_atomicrmw160 = atomicrmw xchg ptr %phic.0.phic.0.phic.0.phic.0., i64 0 release, align 8, !dbg !328, !tbaa !238, !alias.scope !91, !noalias !92
  %.not201 = icmp eq i64 %swap_atomicrmw160, 0, !dbg !329
  br i1 %.not201, label %L327, label %L329, !dbg !330

fail39:                                           ; preds = %L89
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !130
  unreachable, !dbg !130

pass40:                                           ; preds = %L89
  %.size_ptr41 = getelementptr inbounds nuw i8, ptr %14, i64 16, !dbg !331
  %.size42.0.copyload = load i64, ptr %.size_ptr41, align 8, !dbg !331, !tbaa !79, !alias.scope !83, !noalias !84
  %42 = trunc i64 %.size42.0.copyload to i32, !dbg !332
  %43 = icmp ugt i64 %.size42.0.copyload, 4294967295, !dbg !333
  br i1 %43, label %L100, label %L104, !dbg !334

emptymem:                                         ; preds = %L130
  %"jl_global#3" = load ptr, ptr @"jl_global#3", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !78
  br label %retval, !dbg !172

pass64:                                           ; preds = %L130
  %44 = shl nuw nsw i64 %22, 3, !dbg !172
  %"+Core.GenericMemory#0" = load ptr, ptr @"+Core.GenericMemory#0", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %gc_slot_addr_5251 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5251, align 8
  %ptls_field287 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !172
  %ptls_load288 = load ptr, ptr %ptls_field287, align 8, !dbg !172, !tbaa !15
  %"Memory{taskheap}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load288, i64 %44, ptr nonnull %"+Core.GenericMemory#0") #11, !dbg !172
  %45 = getelementptr inbounds nuw i8, ptr %"Memory{taskheap}[]", i64 8, !dbg !172
  %46 = load ptr, ptr %45, align 8, !dbg !172
  call void @llvm.memset.p0.i64(ptr align 8 %46, i8 0, i64 %44, i1 false), !dbg !172
  store i64 %22, ptr %"Memory{taskheap}[]", align 16, !dbg !172, !tbaa !242, !alias.scope !245, !noalias !246
  br label %retval, !dbg !172

retval:                                           ; preds = %pass64, %emptymem
  %47 = phi ptr [ %"Memory{taskheap}[]", %pass64 ], [ %"jl_global#3", %emptymem ], !dbg !172
  %memory_data_ptr = getelementptr inbounds nuw i8, ptr %47, i64 8, !dbg !335
  %memory_data = load ptr, ptr %memory_data_ptr, align 8, !dbg !335, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !78
  %"+Core.Array#0" = load ptr, ptr @"+Core.Array#0", align 8, !dbg !337, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %gc_slot_addr_5252 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5252, align 8
  %gc_slot_addr_3253 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 40
  store ptr %47, ptr %gc_slot_addr_3253, align 8
  %ptls_field291 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !337
  %ptls_load292 = load ptr, ptr %ptls_field291, align 8, !dbg !337, !tbaa !15
  %48 = ptrtoint ptr %"+Core.Array#0" to i64, !dbg !337
  %"new::Array" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load292, i32 600, i32 32, i64 %48) #11, !dbg !337
  store ptr %memory_data, ptr %"new::Array", align 8, !dbg !337, !tbaa !89, !alias.scope !91, !noalias !92
  %.repack207 = getelementptr inbounds nuw i8, ptr %"new::Array", i64 8, !dbg !337
  store ptr %47, ptr %.repack207, align 8, !dbg !337, !tbaa !89, !alias.scope !91, !noalias !92
  %"new::Array.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array", i64 16, !dbg !337
  store i64 %22, ptr %"new::Array.size_ptr", align 8, !dbg !337, !tbaa !79, !alias.scope !91, !noalias !92
  %.not209 = icmp eq i64 %.size42.0.copyload, 0, !dbg !338
  br i1 %.not209, label %L218, label %L146, !dbg !340
}
--- end of multiq_size
