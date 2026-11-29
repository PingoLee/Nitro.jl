# 1.15.0-DEV.976 28bdb56e6b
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
  %pointerref = load ptr, ptr @jl_n_threads_per_pool.found.jit, align 1024, !dbg !22, !tbaa !32, !alias.scope !34, !noalias !40
  %2 = sext i8 %"tpid::Int8" to i64, !dbg !42
  %3 = add nsw i64 %2, 1, !dbg !48
  %4 = getelementptr inbounds [4 x i8], ptr %pointerref, i64 %2, !dbg !52
  %pointerref1 = load i32, ptr %4, align 1, !dbg !52, !tbaa !32, !alias.scope !34, !noalias !40
  %5 = sext i32 %pointerref1 to i64, !dbg !53
  %6 = zext i32 %pointerref1 to i64, !dbg !58
  %.not = icmp eq i64 %5, %6, !dbg !64
  br i1 %.not, label %L17, label %L13, !dbg !65

L13:                                              ; preds = %top
  %"jl_sym#trunc#0184" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !66, !tbaa !19, !invariant.load !10, !nonnull !10
  %7 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !66, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0184", ptr nonnull %7, i64 signext %5) #5, !dbg !66, !julia.reset_safe !10
  unreachable, !dbg !66

L17:                                              ; preds = %top
  %. = call i32 @llvm.umax.i32(i32 %pointerref1, i32 1), !dbg !69
  %"jl_global#0" = load ptr, ptr @"jl_global#0", align 8, !dbg !70, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !78, !align !79
  %.size_ptr = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 16, !dbg !70
  %.size.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !70, !tbaa !80, !alias.scope !84, !noalias !85
  %.not197 = icmp ugt i64 %.size.0.copyload, %2, !dbg !86
  br i1 %.not197, label %L37, label %L34, !dbg !87

L34:                                              ; preds = %L17
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !88, !julia.reset_safe !10
  unreachable, !dbg !88

L37:                                              ; preds = %L17
  %memoryref_data = load ptr, ptr %"jl_global#0", align 8, !dbg !89, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  %8 = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 8, !dbg !89
  %memoryref_byteoffset = shl nsw i64 %2, 3, !dbg !94
  %memoryref_data3 = getelementptr inbounds i8, ptr %memoryref_data, i64 %memoryref_byteoffset, !dbg !95
  %9 = load atomic ptr, ptr %memoryref_data3 unordered, align 8, !dbg !95, !tbaa !96, !alias.scope !98, !noalias !99, !dereferenceable_or_null !78, !align !79
  %jl_undefref_exception = load ptr, ptr @jl_undefref_exception, align 8, !dbg !95, !tbaa !19, !invariant.load !10, !nonnull !10
  %.not198 = icmp eq ptr %9, null, !dbg !95
  br i1 %.not198, label %fail, label %pass, !dbg !95

L48:                                              ; preds = %pass
  %"jl_sym#trunc#0179" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !100, !tbaa !19, !invariant.load !10, !nonnull !10
  %10 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !100, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0179", ptr nonnull %10, i64 signext %.size5.0.copyload) #5, !dbg !100, !julia.reset_safe !10
  unreachable, !dbg !100

L52:                                              ; preds = %pass
  %11 = trunc nuw i64 %.size5.0.copyload to i32, !dbg !104
  %12 = shl i32 %., 1, !dbg !105
  %.not199 = icmp ugt i32 %12, %11, !dbg !108
  br i1 %.not199, label %L58, label %L344, !dbg !110

L58:                                              ; preds = %L52
  %"jl_global#1" = load ptr, ptr @"jl_global#1", align 8, !dbg !111, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !78, !align !79
  %.size_ptr8 = getelementptr inbounds nuw i8, ptr %"jl_global#1", i64 16, !dbg !111
  %.size9.0.copyload = load i64, ptr %.size_ptr8, align 8, !dbg !111, !tbaa !80, !alias.scope !84, !noalias !85
  %.not200 = icmp ugt i64 %.size9.0.copyload, %2, !dbg !119
  br i1 %.not200, label %L69, label %L66, !dbg !120

L66:                                              ; preds = %L58
  call swiftcc void @j__throw_boundserror_indices_2(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#1", i64 signext %3) #5, !dbg !121, !julia.reset_safe !10
  unreachable, !dbg !121

L69:                                              ; preds = %L58
  %memoryref_data13 = load ptr, ptr %"jl_global#1", align 8, !dbg !122, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  %memoryref_data19 = getelementptr inbounds i8, ptr %memoryref_data13, i64 %memoryref_byteoffset, !dbg !123
  %13 = load atomic ptr, ptr %memoryref_data19 unordered, align 8, !dbg !123, !tbaa !96, !alias.scope !98, !noalias !99, !dereferenceable_or_null !79, !align !79
  %.not201 = icmp eq ptr %13, null, !dbg !123
  br i1 %.not201, label %fail21, label %pass22, !dbg !123

L86:                                              ; preds = %try
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !124, !julia.reset_safe !10
  unreachable, !dbg !124

L89:                                              ; preds = %try
  %memoryref_data32 = load ptr, ptr %"jl_global#0", align 8, !dbg !129, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  %memoryref_data38 = getelementptr inbounds i8, ptr %memoryref_data32, i64 %memoryref_byteoffset, !dbg !130
  %14 = load atomic ptr, ptr %memoryref_data38 unordered, align 8, !dbg !130, !tbaa !96, !alias.scope !98, !noalias !99, !dereferenceable_or_null !78, !align !79
  %.not204 = icmp eq ptr %14, null, !dbg !130
  br i1 %.not204, label %fail40, label %pass41, !dbg !130

L100:                                             ; preds = %pass41
  %"jl_sym#trunc#0156" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10
  %15 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0156", ptr nonnull %15, i64 signext %.size43.0.copyload) #5, !dbg !131, !julia.reset_safe !10
  unreachable, !dbg !131

L104:                                             ; preds = %pass41
  %pointerref49 = load ptr, ptr @jl_n_threads_per_pool.found47.jit, align 1024, !dbg !135, !tbaa !32, !alias.scope !34, !noalias !40
  %16 = getelementptr inbounds [4 x i8], ptr %pointerref49, i64 %2, !dbg !139
  %pointerref51 = load i32, ptr %16, align 1, !dbg !139, !tbaa !32, !alias.scope !34, !noalias !40
  %17 = sext i32 %pointerref51 to i64, !dbg !141
  %18 = zext i32 %pointerref51 to i64, !dbg !143
  %.not205 = icmp eq i64 %17, %18, !dbg !146
  br i1 %.not205, label %L120, label %L116, !dbg !147

L116:                                             ; preds = %L104
  %"jl_sym#trunc#0" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10
  %19 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0", ptr nonnull %19, i64 signext %17) #5, !dbg !148, !julia.reset_safe !10
  unreachable, !dbg !148

L120:                                             ; preds = %L104
  %.186 = call i32 @llvm.umax.i32(i32 %pointerref51, i32 1), !dbg !149
  %20 = shl i32 %.186, 1, !dbg !150
  %.not207.not.not = icmp ugt i32 %20, %42, !dbg !152
  br i1 %.not207.not.not, label %L130, label %L296, !dbg !153

L130:                                             ; preds = %L120
  %21 = add i32 %20, %42, !dbg !154
  %22 = zext i32 %21 to i64, !dbg !156
  %memorynew_empty = icmp eq i32 %21, 0, !dbg !172
  br i1 %memorynew_empty, label %emptymem, label %pass65, !dbg !172

L146:                                             ; preds = %retval
  br i1 %memorynew_empty, label %L161, label %L154, !dbg !177

L154:                                             ; preds = %L146
  %.not212 = icmp samesign ugt i64 %.size43.0.copyload, %22, !dbg !187
  %gc_slot_addr_4243 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  br i1 %.not212, label %L163, label %L207, !dbg !189

L161:                                             ; preds = %L146
  store ptr null, ptr %gc_slot_addr_3254, align 8, !dbg !190
  store ptr null, ptr %gc_slot_addr_5253, align 8, !dbg !190
  %gc_slot_addr_4 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4, align 16
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext 1) #5, !dbg !190, !julia.reset_safe !10
  unreachable, !dbg !190

L163:                                             ; preds = %L154
  %23 = add nuw nsw i64 %22, 1, !dbg !191
  store ptr null, ptr %gc_slot_addr_3254, align 8, !dbg !192
  store ptr null, ptr %gc_slot_addr_5253, align 8, !dbg !192
  store ptr %"new::Array", ptr %gc_slot_addr_4243, align 16
  call swiftcc void @j_throw_boundserror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %23) #5, !dbg !192, !julia.reset_safe !10
  unreachable, !dbg !192

L207:                                             ; preds = %L154
  %24 = getelementptr inbounds nuw i8, ptr %14, i64 8, !dbg !193
  %memoryref_mem141 = load ptr, ptr %24, align 8, !dbg !193, !tbaa !90, !alias.scope !92, !noalias !93, !dereferenceable_or_null !68, !align !79
  %memoryref_data140 = load ptr, ptr %14, align 8, !dbg !193, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  store ptr %"new::Array", ptr %gc_slot_addr_4243, align 16
  %gc_slot_addr_2 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %memoryref_mem141, ptr %gc_slot_addr_2, align 16
  call void @jlplt_jl_genericmemory_copyto_0_got.jit(ptr nonnull %47, ptr nonnull %memory_data, ptr %memoryref_mem141, ptr %memoryref_data140, i64 %.size43.0.copyload), !dbg !194
  %.size72.0.copyload.pre = load i64, ptr %.size_ptr42, align 8, !dbg !198, !tbaa !80, !alias.scope !84, !noalias !85
  br label %L218, !dbg !200

L218:                                             ; preds = %L207, %retval
  %.size72.0.copyload = phi i64 [ %.size72.0.copyload.pre, %L207 ], [ 0, %retval ], !dbg !198
  %25 = add i64 %.size72.0.copyload, 1, !dbg !201
  %.not213 = icmp sgt i64 %25, %22, !dbg !202
  %value_phi73 = select i1 %.not213, i64 %.size72.0.copyload, i64 %22, !dbg !214
  %.not214 = icmp slt i64 %value_phi73, %25, !dbg !215
  br i1 %.not214, label %L278, label %L240.preheader, !dbg !223

L240.preheader:                                   ; preds = %L218
  %"+Main.Base.Threads.SpinLock#0" = load ptr, ptr @"+Main.Base.Threads.SpinLock#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %"+Core.GenericMemory#1" = load ptr, ptr @"+Core.GenericMemory#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %"+Core.Array#1" = load ptr, ptr @"+Core.Array#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %"+Main.Base.Partr.taskheap#0" = load ptr, ptr @"+Main.Base.Partr.taskheap#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %"new::Array.size.0.copyload.pre" = load i64, ptr %"new::Array.size_ptr", align 8, !dbg !224, !tbaa !80, !alias.scope !84, !noalias !85
  br label %L240, !dbg !232

L240:                                             ; preds = %L240.preheader, %33
  %value_phi77 = phi i64 [ %34, %33 ], [ %25, %L240.preheader ]
  %gc_slot_addr_4245 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4245, align 16
  %ptls_load268 = load ptr, ptr %ptls_field292, align 8, !dbg !233, !tbaa !15
  %26 = ptrtoint ptr %"+Main.Base.Threads.SpinLock#0" to i64, !dbg !233
  %"new::SpinLock" = call noalias nonnull align 8 dereferenceable(8) ptr @ijl_gc_small_alloc(ptr %ptls_load268, i32 552, i32 16, i64 %26) #11, !dbg !233
  store i64 0, ptr %"new::SpinLock", align 8, !dbg !233, !tbaa !238, !alias.scope !92, !noalias !93
  store ptr %"new::SpinLock", ptr %gc_slot_addr_3254, align 8
  %"Memory{Task}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load268, i64 2048, ptr nonnull %"+Core.GenericMemory#1") #11, !dbg !240
  %27 = getelementptr inbounds nuw i8, ptr %"Memory{Task}[]", i64 8, !dbg !240
  %28 = load ptr, ptr %27, align 8, !dbg !240
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(2048) %28, i8 0, i64 2048, i1 false), !dbg !240
  store i64 256, ptr %"Memory{Task}[]", align 16, !dbg !240, !tbaa !242, !alias.scope !245, !noalias !246
  %memory_data82 = load ptr, ptr %27, align 8, !dbg !247, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !79
  %gc_slot_addr_2247 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %"Memory{Task}[]", ptr %gc_slot_addr_2247, align 16
  %ptls_load274 = load ptr, ptr %ptls_field292, align 8, !dbg !252, !tbaa !15
  %29 = ptrtoint ptr %"+Core.Array#1" to i64, !dbg !252
  %"new::Array86" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load274, i32 600, i32 32, i64 %29) #11, !dbg !252
  store ptr %memory_data82, ptr %"new::Array86", align 8, !dbg !252, !tbaa !90, !alias.scope !92, !noalias !93
  %.repack215 = getelementptr inbounds nuw i8, ptr %"new::Array86", i64 8, !dbg !252
  store ptr %"Memory{Task}[]", ptr %.repack215, align 8, !dbg !252, !tbaa !90, !alias.scope !92, !noalias !93
  %"new::Array86.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array86", i64 16, !dbg !252
  store i64 256, ptr %"new::Array86.size_ptr", align 8, !dbg !252, !tbaa !80, !alias.scope !92, !noalias !93
  store ptr %"new::Array86", ptr %gc_slot_addr_2247, align 16
  %30 = ptrtoint ptr %"+Main.Base.Partr.taskheap#0" to i64, !dbg !253
  %"new::taskheap" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load274, i32 600, i32 32, i64 %30) #11, !dbg !253
  store ptr null, ptr %"new::taskheap", align 8, !dbg !253
  %31 = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 8, !dbg !253
  store ptr null, ptr %31, align 8, !dbg !253
  store atomic ptr %"new::SpinLock", ptr %"new::taskheap" release, align 8, !dbg !253, !tbaa !238, !alias.scope !245, !noalias !246
  store atomic ptr %"new::Array86", ptr %31 release, align 8, !dbg !253, !tbaa !238, !alias.scope !245, !noalias !246
  %"new::taskheap.ntasks_ptr" = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 16, !dbg !253
  store i32 0, ptr %"new::taskheap.ntasks_ptr", align 8, !dbg !253, !tbaa !238, !alias.scope !92, !noalias !93
  %"new::taskheap.priority_ptr" = getelementptr inbounds nuw i8, ptr %"new::taskheap", i64 20, !dbg !253
  store i16 -1, ptr %"new::taskheap.priority_ptr", align 4, !dbg !253, !tbaa !238, !alias.scope !92, !noalias !93
  %32 = add i64 %value_phi77, -1, !dbg !254
  %.not217 = icmp ult i64 %32, %"new::Array.size.0.copyload.pre", !dbg !255
  br i1 %.not217, label %L260, label %L257, !dbg !232

L257:                                             ; preds = %L240
  store ptr null, ptr %gc_slot_addr_2247, align 16, !dbg !256
  store ptr null, ptr %gc_slot_addr_3254, align 8, !dbg !256
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %value_phi77) #5, !dbg !256, !julia.reset_safe !10
  unreachable, !dbg !256

L260:                                             ; preds = %L240
  %memoryref_data90 = load ptr, ptr %"new::Array", align 8, !dbg !257, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  %memoryref_mem98 = load ptr, ptr %.repack208, align 8, !dbg !257, !tbaa !90, !alias.scope !92, !noalias !93, !dereferenceable_or_null !68, !align !79
  %memoryref_byteoffset93 = shl i64 %32, 3, !dbg !261
  %memoryref_data97 = getelementptr inbounds i8, ptr %memoryref_data90, i64 %memoryref_byteoffset93, !dbg !262
  %memoryref_mem98.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem98, i64 -8, !dbg !262
  %memoryref_mem98.tag = load atomic volatile i64, ptr %memoryref_mem98.tag_addr unordered, align 8, !dbg !262, !tbaa !263, !range !265
  %parent_bits = and i64 %memoryref_mem98.tag, 3, !dbg !262
  %parent_old_marked = icmp eq i64 %parent_bits, 3, !dbg !262
  br i1 %parent_old_marked, label %may_trigger_wb, label %33, !dbg !262

may_trigger_wb:                                   ; preds = %L260
  %parent_threshold = and i64 %memoryref_mem98.tag, 4, !dbg !262
  %"new::taskheap.tag_addr" = getelementptr inbounds i8, ptr %"new::taskheap", i64 -8, !dbg !262
  %"new::taskheap.tag" = load atomic volatile i64, ptr %"new::taskheap.tag_addr" unordered, align 8, !dbg !262, !tbaa !263, !range !265
  %child_level = and i64 %"new::taskheap.tag", 9, !dbg !262
  %should_trigger_wb.not = icmp samesign ugt i64 %child_level, %parent_threshold, !dbg !262
  br i1 %should_trigger_wb.not, label %33, label %trigger_wb, !dbg !262, !prof !266

trigger_wb:                                       ; preds = %may_trigger_wb
  call void @ijl_gc_queue_root(ptr %memoryref_mem98), !dbg !262
  br label %33, !dbg !262

33:                                               ; preds = %trigger_wb, %may_trigger_wb, %L260
  store atomic ptr %"new::taskheap", ptr %memoryref_data97 release, align 8, !dbg !262, !tbaa !96, !alias.scope !98, !noalias !99
  %.not218 = icmp eq i64 %value_phi77, %value_phi73, !dbg !267
  %34 = add i64 %value_phi77, 1, !dbg !272
  br i1 %.not218, label %L278, label %L240, !dbg !273

L278:                                             ; preds = %33, %L218
  %.size104.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !274, !tbaa !80, !alias.scope !84, !noalias !85
  %.not219 = icmp ugt i64 %.size104.0.copyload, %2, !dbg !280
  br i1 %.not219, label %L289, label %L286, !dbg !281

L286:                                             ; preds = %L278
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !282, !julia.reset_safe !10
  unreachable, !dbg !282

L289:                                             ; preds = %L278
  %memoryref_data108 = load ptr, ptr %"jl_global#0", align 8, !dbg !283, !tbaa !90, !alias.scope !92, !noalias !93, !align !79
  %memoryref_mem116 = load ptr, ptr %8, align 8, !dbg !283, !tbaa !90, !alias.scope !92, !noalias !93, !dereferenceable_or_null !68, !align !79
  %memoryref_data115 = getelementptr inbounds i8, ptr %memoryref_data108, i64 %memoryref_byteoffset, !dbg !285
  %memoryref_mem116.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem116, i64 -8, !dbg !285
  %memoryref_mem116.tag = load atomic volatile i64, ptr %memoryref_mem116.tag_addr unordered, align 8, !dbg !285, !tbaa !263, !range !265
  %parent_bits294 = and i64 %memoryref_mem116.tag, 3, !dbg !285
  %parent_old_marked295 = icmp eq i64 %parent_bits294, 3, !dbg !285
  br i1 %parent_old_marked295, label %may_trigger_wb296, label %35, !dbg !285

may_trigger_wb296:                                ; preds = %L289
  %parent_threshold297 = and i64 %memoryref_mem116.tag, 4, !dbg !285
  %"new::Array.tag_addr" = getelementptr inbounds i8, ptr %"new::Array", i64 -8, !dbg !285
  %"new::Array.tag" = load atomic volatile i64, ptr %"new::Array.tag_addr" unordered, align 8, !dbg !285, !tbaa !263, !range !265
  %child_level298 = and i64 %"new::Array.tag", 9, !dbg !285
  %should_trigger_wb299.not = icmp samesign ugt i64 %child_level298, %parent_threshold297, !dbg !285
  br i1 %should_trigger_wb299.not, label %35, label %trigger_wb300, !dbg !285, !prof !266

trigger_wb300:                                    ; preds = %may_trigger_wb296
  call void @ijl_gc_queue_root(ptr %memoryref_mem116), !dbg !285
  br label %35, !dbg !285

35:                                               ; preds = %trigger_wb300, %may_trigger_wb296, %L289
  store atomic ptr %"new::Array", ptr %memoryref_data115 release, align 8, !dbg !285, !tbaa !96, !alias.scope !98, !noalias !99
  br label %L296, !dbg !286

L296:                                             ; preds = %L120, %35
  %spec.select = phi i32 [ %21, %35 ], [ %42, %L120 ]
  call void @ijl_pop_handler_noexcept(ptr nonnull %current_task, i32 1), !dbg !128
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !128
  store volatile ptr null, ptr %0, align 16, !dbg !128
  %swap_atomicrmw = atomicrmw xchg ptr %13, i64 0 release, align 8, !dbg !287, !tbaa !238, !alias.scope !92, !noalias !93
  %.not220 = icmp eq i64 %swap_atomicrmw, 0, !dbg !292
  br i1 %.not220, label %L303, label %L305, !dbg !293

L303:                                             ; preds = %L296
  %"jl_global#2" = load ptr, ptr @"jl_global#2", align 8, !dbg !294, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2") #5, !dbg !294, !julia.reset_safe !10
  unreachable, !dbg !294

L305:                                             ; preds = %L296
  %ptls_load60 = load ptr, ptr %ptls_field, align 8, !dbg !295, !tbaa !15
  %finalizers_inhibited_ptr = getelementptr inbounds nuw i8, ptr %ptls_load60, i64 136, !dbg !295
  %finalizers_inhibited = load i32, ptr %finalizers_inhibited_ptr, align 4, !dbg !295
  %finalizers_inhibited_dec = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited, i32 1), !dbg !295
  store i32 %finalizers_inhibited_dec, ptr %finalizers_inhibited_ptr, align 4, !dbg !295
  %atomic_pointerref = load atomic i32, ptr @jl_gc_have_pending_finalizers.found.jit monotonic, align 8, !dbg !299, !tbaa !32, !alias.scope !34, !noalias !40
  %36 = icmp eq i32 %atomic_pointerref, 0, !dbg !301
  br i1 %36, label %L344, label %L313, !dbg !305

L313:                                             ; preds = %L305
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !306
  br label %L344, !dbg !307

L327:                                             ; preds = %catch_enter
  %"jl_global#2162" = load ptr, ptr @"jl_global#2", align 8, !dbg !308, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2162") #5, !dbg !308, !julia.reset_safe !10
  unreachable, !dbg !308

L329:                                             ; preds = %catch_enter
  %ptls_load166 = load ptr, ptr %ptls_field, align 8, !dbg !309, !tbaa !15
  %finalizers_inhibited_ptr167 = getelementptr inbounds nuw i8, ptr %ptls_load166, i64 136, !dbg !309
  %finalizers_inhibited168 = load i32, ptr %finalizers_inhibited_ptr167, align 4, !dbg !309
  %finalizers_inhibited_dec169 = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited168, i32 1), !dbg !309
  store i32 %finalizers_inhibited_dec169, ptr %finalizers_inhibited_ptr167, align 4, !dbg !309
  %atomic_pointerref174 = load atomic i32, ptr @jl_gc_have_pending_finalizers.found172.jit monotonic, align 8, !dbg !310, !tbaa !32, !alias.scope !34, !noalias !40
  %37 = icmp eq i32 %atomic_pointerref174, 0, !dbg !311
  br i1 %37, label %L342, label %L337, !dbg !312

L337:                                             ; preds = %L329
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !313
  br label %L342, !dbg !314

L342:                                             ; preds = %L337, %L329
  call swiftcc void @j_rethrow_0(ptr nonnull swiftself "gcstack" %pgcstack_arg) #5, !dbg !315
  unreachable, !dbg !315

L344:                                             ; preds = %L305, %L313, %L52
  %value_phi7 = phi i32 [ %11, %L52 ], [ %spec.select, %L313 ], [ %spec.select, %L305 ]
  %frame.prev301 = load ptr, ptr %frame.prev, align 8, !tbaa !15
  store ptr %frame.prev301, ptr %pgcstack_arg, align 8, !tbaa !15
  ret i32 %value_phi7, !dbg !316

fail:                                             ; preds = %L37
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !95
  unreachable, !dbg !95

pass:                                             ; preds = %L37
  %.size_ptr4 = getelementptr inbounds nuw i8, ptr %9, i64 16, !dbg !317
  %.size5.0.copyload = load i64, ptr %.size_ptr4, align 8, !dbg !317, !tbaa !80, !alias.scope !84, !noalias !85
  %38 = icmp ugt i64 %.size5.0.copyload, 4294967295, !dbg !318
  br i1 %38, label %L48, label %L52, !dbg !319

fail21:                                           ; preds = %L69
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !123
  unreachable, !dbg !123

pass22:                                           ; preds = %L69
  %gc_slot_addr_1 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 24
  store ptr %13, ptr %gc_slot_addr_1, align 8
  call swiftcc void @j_lock_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %13), !dbg !320
  store volatile ptr %13, ptr %0, align 16, !dbg !321
  call void @llvm.lifetime.start.p0(ptr nonnull %exception_handler), !dbg !322
  call void @ijl_enter_handler(ptr nonnull %current_task, ptr nonnull %exception_handler), !dbg !322
  %39 = call i32 @__sigsetjmp(ptr nonnull %exception_handler, i32 0) #8, !dbg !322
  %40 = icmp eq i32 %39, 0, !dbg !322
  br i1 %40, label %try, label %catch_enter, !dbg !322

try:                                              ; preds = %pass22
  %41 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 40, !dbg !322
  store ptr %exception_handler, ptr %41, align 8, !dbg !322
  %.size28.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !323, !tbaa !80, !alias.scope !84, !noalias !85
  %.not203 = icmp ugt i64 %.size28.0.copyload, %2, !dbg !326
  br i1 %.not203, label %L89, label %L86, !dbg !327

catch_enter:                                      ; preds = %pass22
  call void @ijl_pop_handler(ptr nonnull %current_task, i32 1), !dbg !322
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !322
  %phic.0.phic.0.phic.0.phic.0. = load volatile ptr, ptr %0, align 16, !dbg !328, !nonnull !10, !dereferenceable !79, !align !79
  store volatile ptr null, ptr %0, align 16, !dbg !328
  %swap_atomicrmw161 = atomicrmw xchg ptr %phic.0.phic.0.phic.0.phic.0., i64 0 release, align 8, !dbg !329, !tbaa !238, !alias.scope !92, !noalias !93
  %.not202 = icmp eq i64 %swap_atomicrmw161, 0, !dbg !330
  br i1 %.not202, label %L327, label %L329, !dbg !331

fail40:                                           ; preds = %L89
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !130
  unreachable, !dbg !130

pass41:                                           ; preds = %L89
  %.size_ptr42 = getelementptr inbounds nuw i8, ptr %14, i64 16, !dbg !332
  %.size43.0.copyload = load i64, ptr %.size_ptr42, align 8, !dbg !332, !tbaa !80, !alias.scope !84, !noalias !85
  %42 = trunc i64 %.size43.0.copyload to i32, !dbg !333
  %43 = icmp ugt i64 %.size43.0.copyload, 4294967295, !dbg !334
  br i1 %43, label %L100, label %L104, !dbg !335

emptymem:                                         ; preds = %L130
  %"jl_global#3" = load ptr, ptr @"jl_global#3", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !68, !align !79
  br label %retval, !dbg !172

pass65:                                           ; preds = %L130
  %44 = shl nuw nsw i64 %22, 3, !dbg !172
  %"+Core.GenericMemory#0" = load ptr, ptr @"+Core.GenericMemory#0", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %gc_slot_addr_5252 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5252, align 8
  %ptls_field288 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !172
  %ptls_load289 = load ptr, ptr %ptls_field288, align 8, !dbg !172, !tbaa !15
  %"Memory{taskheap}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load289, i64 %44, ptr nonnull %"+Core.GenericMemory#0") #11, !dbg !172
  %45 = getelementptr inbounds nuw i8, ptr %"Memory{taskheap}[]", i64 8, !dbg !172
  %46 = load ptr, ptr %45, align 8, !dbg !172
  call void @llvm.memset.p0.i64(ptr align 8 %46, i8 0, i64 %44, i1 false), !dbg !172
  store i64 %22, ptr %"Memory{taskheap}[]", align 16, !dbg !172, !tbaa !242, !alias.scope !245, !noalias !246
  br label %retval, !dbg !172

retval:                                           ; preds = %pass65, %emptymem
  %47 = phi ptr [ %"Memory{taskheap}[]", %pass65 ], [ %"jl_global#3", %emptymem ], !dbg !172
  %memory_data_ptr = getelementptr inbounds nuw i8, ptr %47, i64 8, !dbg !336
  %memory_data = load ptr, ptr %memory_data_ptr, align 8, !dbg !336, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !79
  %"+Core.Array#0" = load ptr, ptr @"+Core.Array#0", align 8, !dbg !338, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !68
  %gc_slot_addr_5253 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5253, align 8
  %gc_slot_addr_3254 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 40
  store ptr %47, ptr %gc_slot_addr_3254, align 8
  %ptls_field292 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !338
  %ptls_load293 = load ptr, ptr %ptls_field292, align 8, !dbg !338, !tbaa !15
  %48 = ptrtoint ptr %"+Core.Array#0" to i64, !dbg !338
  %"new::Array" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load293, i32 600, i32 32, i64 %48) #11, !dbg !338
  store ptr %memory_data, ptr %"new::Array", align 8, !dbg !338, !tbaa !90, !alias.scope !92, !noalias !93
  %.repack208 = getelementptr inbounds nuw i8, ptr %"new::Array", i64 8, !dbg !338
  store ptr %47, ptr %.repack208, align 8, !dbg !338, !tbaa !90, !alias.scope !92, !noalias !93
  %"new::Array.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array", i64 16, !dbg !338
  store i64 %22, ptr %"new::Array.size_ptr", align 8, !dbg !338, !tbaa !80, !alias.scope !92, !noalias !93
  %.not210 = icmp eq i64 %.size43.0.copyload, 0, !dbg !339
  br i1 %.not210, label %L218, label %L146, !dbg !341
}
--- end of multiq_size
--- LLVM IR of Base.Partr.rings_size(Int8,)
; Function Signature: rings_size(Int8)
define swiftcc i32 @julia_rings_size_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, i8 signext %"tpid::Int8") local_unnamed_addr #0 !dbg !4 {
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
  %"jl_sym#trunc#0192" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !65, !tbaa !19, !invariant.load !10, !nonnull !10
  %7 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !65, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0192", ptr nonnull %7, i64 signext %5) #5, !dbg !65, !julia.reset_safe !10
  unreachable, !dbg !65

L17:                                              ; preds = %top
  %. = call i32 @llvm.umax.i32(i32 %pointerref1, i32 1), !dbg !68
  %"jl_global#0" = load ptr, ptr @"jl_global#0", align 8, !dbg !69, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !77, !align !78
  %.size_ptr = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 16, !dbg !69
  %.size.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !69, !tbaa !79, !alias.scope !83, !noalias !84
  %.not205 = icmp ugt i64 %.size.0.copyload, %2, !dbg !85
  br i1 %.not205, label %L37, label %L34, !dbg !86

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
  %.not206 = icmp eq ptr %9, null, !dbg !94
  br i1 %.not206, label %fail, label %pass, !dbg !94

L48:                                              ; preds = %pass
  %"jl_sym#trunc#0187" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !99, !tbaa !19, !invariant.load !10, !nonnull !10
  %10 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !99, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0187", ptr nonnull %10, i64 signext %.size5.0.copyload) #5, !dbg !99, !julia.reset_safe !10
  unreachable, !dbg !99

L52:                                              ; preds = %pass
  %11 = trunc nuw i64 %.size5.0.copyload to i32, !dbg !103
  %12 = shl i32 %., 1, !dbg !104
  %.not207 = icmp ugt i32 %12, %11, !dbg !107
  br i1 %.not207, label %L58, label %common.ret, !dbg !109

common.ret:                                       ; preds = %L308, %L316, %L52
  %common.ret.op = phi i32 [ %11, %L52 ], [ %spec.select, %L316 ], [ %spec.select, %L308 ]
  %frame.prev323 = load ptr, ptr %frame.prev, align 8, !tbaa !15
  store ptr %frame.prev323, ptr %pgcstack_arg, align 8, !tbaa !15
  ret i32 %common.ret.op, !dbg !110

L58:                                              ; preds = %L52
  %"jl_global#1" = load ptr, ptr @"jl_global#1", align 8, !dbg !111, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !77, !align !78
  %.size_ptr7 = getelementptr inbounds nuw i8, ptr %"jl_global#1", i64 16, !dbg !111
  %.size8.0.copyload = load i64, ptr %.size_ptr7, align 8, !dbg !111, !tbaa !79, !alias.scope !83, !noalias !84
  %.not208 = icmp ugt i64 %.size8.0.copyload, %2, !dbg !119
  br i1 %.not208, label %L69, label %L66, !dbg !120

L66:                                              ; preds = %L58
  call swiftcc void @j__throw_boundserror_indices_2(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#1", i64 signext %3) #5, !dbg !121, !julia.reset_safe !10
  unreachable, !dbg !121

L69:                                              ; preds = %L58
  %memoryref_data12 = load ptr, ptr %"jl_global#1", align 8, !dbg !122, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_data18 = getelementptr inbounds i8, ptr %memoryref_data12, i64 %memoryref_byteoffset, !dbg !123
  %13 = load atomic ptr, ptr %memoryref_data18 unordered, align 8, !dbg !123, !tbaa !95, !alias.scope !97, !noalias !98, !dereferenceable_or_null !78, !align !78
  %.not209 = icmp eq ptr %13, null, !dbg !123
  br i1 %.not209, label %fail20, label %pass21, !dbg !123

L86:                                              ; preds = %try
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !124, !julia.reset_safe !10
  unreachable, !dbg !124

L89:                                              ; preds = %try
  %memoryref_data31 = load ptr, ptr %"jl_global#0", align 8, !dbg !129, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_data37 = getelementptr inbounds i8, ptr %memoryref_data31, i64 %memoryref_byteoffset, !dbg !130
  %14 = load atomic ptr, ptr %memoryref_data37 unordered, align 8, !dbg !130, !tbaa !95, !alias.scope !97, !noalias !98, !dereferenceable_or_null !77, !align !78
  %.not212 = icmp eq ptr %14, null, !dbg !130
  br i1 %.not212, label %fail39, label %pass40, !dbg !130

L100:                                             ; preds = %pass40
  %"jl_sym#trunc#0164" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10
  %15 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !131, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0164", ptr nonnull %15, i64 signext %.size42.0.copyload) #5, !dbg !131, !julia.reset_safe !10
  unreachable, !dbg !131

L104:                                             ; preds = %pass40
  %pointerref48 = load ptr, ptr @jl_n_threads_per_pool.found46.jit, align 1024, !dbg !135, !tbaa !31, !alias.scope !33, !noalias !39
  %16 = getelementptr inbounds [4 x i8], ptr %pointerref48, i64 %2, !dbg !139
  %pointerref50 = load i32, ptr %16, align 1, !dbg !139, !tbaa !31, !alias.scope !33, !noalias !39
  %17 = sext i32 %pointerref50 to i64, !dbg !141
  %18 = zext i32 %pointerref50 to i64, !dbg !143
  %.not213 = icmp eq i64 %17, %18, !dbg !146
  br i1 %.not213, label %L120, label %L116, !dbg !147

L116:                                             ; preds = %L104
  %"jl_sym#trunc#0" = load ptr, ptr @"jl_sym#trunc#0", align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10
  %19 = load ptr, ptr getelementptr inbounds nuw (i8, ptr @jl_small_typeof, i64 528), align 8, !dbg !148, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  call swiftcc void @j_throw_inexacterror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_sym#trunc#0", ptr nonnull %19, i64 signext %17) #5, !dbg !148, !julia.reset_safe !10
  unreachable, !dbg !148

L120:                                             ; preds = %L104
  %.194 = call i32 @llvm.umax.i32(i32 %pointerref50, i32 1), !dbg !149
  %20 = shl i32 %.194, 1, !dbg !150
  %.not215.not.not = icmp ugt i32 %20, %45, !dbg !152
  br i1 %.not215.not.not, label %L130, label %L299, !dbg !153

L130:                                             ; preds = %L120
  %21 = add i32 %20, %45, !dbg !154
  %22 = zext i32 %21 to i64, !dbg !156
  %memorynew_empty = icmp eq i32 %21, 0, !dbg !172
  br i1 %memorynew_empty, label %emptymem, label %pass64, !dbg !172

L146:                                             ; preds = %retval
  br i1 %memorynew_empty, label %L161, label %L154, !dbg !177

L154:                                             ; preds = %L146
  %.not220 = icmp samesign ugt i64 %.size42.0.copyload, %22, !dbg !187
  %gc_slot_addr_4253 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  br i1 %.not220, label %L163, label %L207, !dbg !189

L161:                                             ; preds = %L146
  store ptr null, ptr %gc_slot_addr_3268, align 8, !dbg !190
  store ptr null, ptr %gc_slot_addr_5267, align 8, !dbg !190
  %gc_slot_addr_4 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4, align 16
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext 1) #5, !dbg !190, !julia.reset_safe !10
  unreachable, !dbg !190

L163:                                             ; preds = %L154
  %23 = add nuw nsw i64 %22, 1, !dbg !191
  store ptr null, ptr %gc_slot_addr_3268, align 8, !dbg !192
  store ptr null, ptr %gc_slot_addr_5267, align 8, !dbg !192
  store ptr %"new::Array", ptr %gc_slot_addr_4253, align 16
  call swiftcc void @j_throw_boundserror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %23) #5, !dbg !192, !julia.reset_safe !10
  unreachable, !dbg !192

L207:                                             ; preds = %L154
  %24 = getelementptr inbounds nuw i8, ptr %14, i64 8, !dbg !193
  %memoryref_mem149 = load ptr, ptr %24, align 8, !dbg !193, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_data148 = load ptr, ptr %14, align 8, !dbg !193, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  store ptr %"new::Array", ptr %gc_slot_addr_4253, align 16
  %gc_slot_addr_2 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %memoryref_mem149, ptr %gc_slot_addr_2, align 16
  call void @jlplt_jl_genericmemory_copyto_0_got.jit(ptr nonnull %50, ptr nonnull %memory_data, ptr %memoryref_mem149, ptr %memoryref_data148, i64 %.size42.0.copyload), !dbg !194
  %.size71.0.copyload.pre = load i64, ptr %.size_ptr41, align 8, !dbg !198, !tbaa !79, !alias.scope !83, !noalias !84
  br label %L218, !dbg !200

L218:                                             ; preds = %L207, %retval
  %.size71.0.copyload = phi i64 [ %.size71.0.copyload.pre, %L207 ], [ 0, %retval ], !dbg !198
  %25 = add i64 %.size71.0.copyload, 1, !dbg !201
  %.not221 = icmp sgt i64 %25, %22, !dbg !202
  %value_phi72 = select i1 %.not221, i64 %.size71.0.copyload, i64 %22, !dbg !214
  %.not222 = icmp slt i64 %value_phi72, %25, !dbg !215
  br i1 %.not222, label %L281, label %L240.preheader, !dbg !223

L240.preheader:                                   ; preds = %L218
  %"+Main.Base.Threads.SpinLock#0" = load ptr, ptr @"+Main.Base.Threads.SpinLock#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.GenericMemory#1" = load ptr, ptr @"+Core.GenericMemory#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.Array#1" = load ptr, ptr @"+Core.Array#1", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.GenericMemory#2" = load ptr, ptr @"+Core.GenericMemory#2", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Core.Array#2" = load ptr, ptr @"+Core.Array#2", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"+Main.Base.Partr.fqueue#0" = load ptr, ptr @"+Main.Base.Partr.fqueue#0", align 8, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %"new::Array.size.0.copyload.pre" = load i64, ptr %"new::Array.size_ptr", align 8, !dbg !224, !tbaa !79, !alias.scope !83, !noalias !84
  br label %L240, !dbg !232

L240:                                             ; preds = %L240.preheader, %36
  %value_phi76 = phi i64 [ %37, %36 ], [ %25, %L240.preheader ]
  %gc_slot_addr_4255 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 48
  store ptr %"new::Array", ptr %gc_slot_addr_4255, align 16
  %ptls_load282 = load ptr, ptr %ptls_field314, align 8, !dbg !233, !tbaa !15
  %26 = ptrtoint ptr %"+Main.Base.Threads.SpinLock#0" to i64, !dbg !233
  %"new::SpinLock" = call noalias nonnull align 8 dereferenceable(8) ptr @ijl_gc_small_alloc(ptr %ptls_load282, i32 552, i32 16, i64 %26) #11, !dbg !233
  store i64 0, ptr %"new::SpinLock", align 8, !dbg !233, !tbaa !238, !alias.scope !91, !noalias !92
  store ptr %"new::SpinLock", ptr %gc_slot_addr_3268, align 8
  %"Memory{Task}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load282, i64 2048, ptr nonnull %"+Core.GenericMemory#1") #11, !dbg !240
  %27 = getelementptr inbounds nuw i8, ptr %"Memory{Task}[]", i64 8, !dbg !240
  %28 = load ptr, ptr %27, align 8, !dbg !240
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(2048) %28, i8 0, i64 2048, i1 false), !dbg !240
  store i64 256, ptr %"Memory{Task}[]", align 16, !dbg !240, !tbaa !242, !alias.scope !245, !noalias !246
  %memory_data81 = load ptr, ptr %27, align 8, !dbg !247, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !78
  %gc_slot_addr_2257 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 32
  store ptr %"Memory{Task}[]", ptr %gc_slot_addr_2257, align 16
  %ptls_load288 = load ptr, ptr %ptls_field314, align 8, !dbg !252, !tbaa !15
  %29 = ptrtoint ptr %"+Core.Array#1" to i64, !dbg !252
  %"new::Array85" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load288, i32 600, i32 32, i64 %29) #11, !dbg !252
  store ptr %memory_data81, ptr %"new::Array85", align 8, !dbg !252, !tbaa !89, !alias.scope !91, !noalias !92
  %.repack223 = getelementptr inbounds nuw i8, ptr %"new::Array85", i64 8, !dbg !252
  store ptr %"Memory{Task}[]", ptr %.repack223, align 8, !dbg !252, !tbaa !89, !alias.scope !91, !noalias !92
  %"new::Array85.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array85", i64 16, !dbg !252
  store i64 256, ptr %"new::Array85.size_ptr", align 8, !dbg !252, !tbaa !79, !alias.scope !91, !noalias !92
  store ptr null, ptr %gc_slot_addr_2257, align 16, !dbg !253
  store ptr %"new::Array85", ptr %gc_slot_addr_5267, align 8
  %"Memory{UInt64}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load288, i64 2048, ptr nonnull %"+Core.GenericMemory#2") #11, !dbg !253
  %30 = getelementptr inbounds nuw i8, ptr %"Memory{UInt64}[]", i64 8, !dbg !253
  store i64 256, ptr %"Memory{UInt64}[]", align 16, !dbg !253, !tbaa !242, !alias.scope !245, !noalias !246
  %memory_data88 = load ptr, ptr %30, align 8, !dbg !254, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !78
  store ptr %"Memory{UInt64}[]", ptr %gc_slot_addr_2257, align 16
  %31 = ptrtoint ptr %"+Core.Array#2" to i64, !dbg !255
  %"new::Array92" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load288, i32 600, i32 32, i64 %31) #11, !dbg !255
  store ptr %memory_data88, ptr %"new::Array92", align 8, !dbg !255, !tbaa !89, !alias.scope !91, !noalias !92
  %.repack225 = getelementptr inbounds nuw i8, ptr %"new::Array92", i64 8, !dbg !255
  store ptr %"Memory{UInt64}[]", ptr %.repack225, align 8, !dbg !255, !tbaa !89, !alias.scope !91, !noalias !92
  %"new::Array92.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array92", i64 16, !dbg !255
  store i64 256, ptr %"new::Array92.size_ptr", align 8, !dbg !255, !tbaa !79, !alias.scope !91, !noalias !92
  store ptr %"new::Array92", ptr %gc_slot_addr_2257, align 16
  %32 = ptrtoint ptr %"+Main.Base.Partr.fqueue#0" to i64, !dbg !256
  %"new::fqueue" = call noalias nonnull align 8 dereferenceable(152) ptr @ijl_gc_small_alloc(ptr %ptls_load288, i32 960, i32 160, i64 %32) #11, !dbg !256
  store ptr null, ptr %"new::fqueue", align 8, !dbg !256
  %33 = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 8, !dbg !256
  store ptr null, ptr %33, align 8, !dbg !256
  %34 = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 16, !dbg !256
  store ptr null, ptr %34, align 8, !dbg !256
  store atomic ptr %"new::SpinLock", ptr %"new::fqueue" release, align 8, !dbg !256, !tbaa !238, !alias.scope !245, !noalias !246
  store atomic ptr %"new::Array85", ptr %33 release, align 8, !dbg !256, !tbaa !238, !alias.scope !91, !noalias !92
  store atomic ptr %"new::Array92", ptr %34 release, align 8, !dbg !256, !tbaa !238, !alias.scope !91, !noalias !92
  %"new::fqueue.head_ptr" = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 24, !dbg !256
  store i64 1, ptr %"new::fqueue.head_ptr", align 8, !dbg !256, !tbaa !238, !alias.scope !91, !noalias !92
  %"new::fqueue.n_ptr" = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 32, !dbg !256
  store i32 0, ptr %"new::fqueue.n_ptr", align 8, !dbg !256, !tbaa !238, !alias.scope !91, !noalias !92
  %"new::fqueue.hstamp_ptr" = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 40, !dbg !256
  store i64 -1, ptr %"new::fqueue.hstamp_ptr", align 8, !dbg !256, !tbaa !238, !alias.scope !91, !noalias !92
  %"new::fqueue.next_ptr" = getelementptr inbounds nuw i8, ptr %"new::fqueue", i64 48, !dbg !256
  %35 = add i64 %value_phi76, -1, !dbg !257
  %.not227 = icmp ult i64 %35, %"new::Array.size.0.copyload.pre", !dbg !258
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(104) %"new::fqueue.next_ptr", i8 0, i64 104, i1 false), !dbg !256
  br i1 %.not227, label %L263, label %L260, !dbg !232

L260:                                             ; preds = %L240
  store ptr null, ptr %gc_slot_addr_2257, align 16, !dbg !259
  store ptr null, ptr %gc_slot_addr_3268, align 8, !dbg !259
  store ptr null, ptr %gc_slot_addr_5267, align 8, !dbg !259
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %value_phi76) #5, !dbg !259, !julia.reset_safe !10
  unreachable, !dbg !259

L263:                                             ; preds = %L240
  %memoryref_data98 = load ptr, ptr %"new::Array", align 8, !dbg !260, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_mem106 = load ptr, ptr %.repack216, align 8, !dbg !260, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_byteoffset101 = shl i64 %35, 3, !dbg !264
  %memoryref_data105 = getelementptr inbounds i8, ptr %memoryref_data98, i64 %memoryref_byteoffset101, !dbg !265
  %memoryref_mem106.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem106, i64 -8, !dbg !265
  %memoryref_mem106.tag = load atomic volatile i64, ptr %memoryref_mem106.tag_addr unordered, align 8, !dbg !265, !tbaa !266, !range !268
  %parent_bits = and i64 %memoryref_mem106.tag, 3, !dbg !265
  %parent_old_marked = icmp eq i64 %parent_bits, 3, !dbg !265
  br i1 %parent_old_marked, label %may_trigger_wb, label %36, !dbg !265

may_trigger_wb:                                   ; preds = %L263
  %parent_threshold = and i64 %memoryref_mem106.tag, 4, !dbg !265
  %"new::fqueue.tag_addr" = getelementptr inbounds i8, ptr %"new::fqueue", i64 -8, !dbg !265
  %"new::fqueue.tag" = load atomic volatile i64, ptr %"new::fqueue.tag_addr" unordered, align 8, !dbg !265, !tbaa !266, !range !268
  %child_level = and i64 %"new::fqueue.tag", 9, !dbg !265
  %should_trigger_wb.not = icmp samesign ugt i64 %child_level, %parent_threshold, !dbg !265
  br i1 %should_trigger_wb.not, label %36, label %trigger_wb, !dbg !265, !prof !269

trigger_wb:                                       ; preds = %may_trigger_wb
  call void @ijl_gc_queue_root(ptr %memoryref_mem106), !dbg !265
  br label %36, !dbg !265

36:                                               ; preds = %trigger_wb, %may_trigger_wb, %L263
  store atomic ptr %"new::fqueue", ptr %memoryref_data105 release, align 8, !dbg !265, !tbaa !95, !alias.scope !97, !noalias !98
  %.not228 = icmp eq i64 %value_phi76, %value_phi72, !dbg !270
  %37 = add i64 %value_phi76, 1, !dbg !275
  br i1 %.not228, label %L281, label %L240, !dbg !276

L281:                                             ; preds = %36, %L218
  %.size112.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !277, !tbaa !79, !alias.scope !83, !noalias !84
  %.not229 = icmp ugt i64 %.size112.0.copyload, %2, !dbg !283
  br i1 %.not229, label %L292, label %L289, !dbg !284

L289:                                             ; preds = %L281
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext %3) #5, !dbg !285, !julia.reset_safe !10
  unreachable, !dbg !285

L292:                                             ; preds = %L281
  %memoryref_data116 = load ptr, ptr %"jl_global#0", align 8, !dbg !286, !tbaa !89, !alias.scope !91, !noalias !92, !align !78
  %memoryref_mem124 = load ptr, ptr %8, align 8, !dbg !286, !tbaa !89, !alias.scope !91, !noalias !92, !dereferenceable_or_null !67, !align !78
  %memoryref_data123 = getelementptr inbounds i8, ptr %memoryref_data116, i64 %memoryref_byteoffset, !dbg !288
  %memoryref_mem124.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem124, i64 -8, !dbg !288
  %memoryref_mem124.tag = load atomic volatile i64, ptr %memoryref_mem124.tag_addr unordered, align 8, !dbg !288, !tbaa !266, !range !268
  %parent_bits316 = and i64 %memoryref_mem124.tag, 3, !dbg !288
  %parent_old_marked317 = icmp eq i64 %parent_bits316, 3, !dbg !288
  br i1 %parent_old_marked317, label %may_trigger_wb318, label %38, !dbg !288

may_trigger_wb318:                                ; preds = %L292
  %parent_threshold319 = and i64 %memoryref_mem124.tag, 4, !dbg !288
  %"new::Array.tag_addr" = getelementptr inbounds i8, ptr %"new::Array", i64 -8, !dbg !288
  %"new::Array.tag" = load atomic volatile i64, ptr %"new::Array.tag_addr" unordered, align 8, !dbg !288, !tbaa !266, !range !268
  %child_level320 = and i64 %"new::Array.tag", 9, !dbg !288
  %should_trigger_wb321.not = icmp samesign ugt i64 %child_level320, %parent_threshold319, !dbg !288
  br i1 %should_trigger_wb321.not, label %38, label %trigger_wb322, !dbg !288, !prof !269

trigger_wb322:                                    ; preds = %may_trigger_wb318
  call void @ijl_gc_queue_root(ptr %memoryref_mem124), !dbg !288
  br label %38, !dbg !288

38:                                               ; preds = %trigger_wb322, %may_trigger_wb318, %L292
  store atomic ptr %"new::Array", ptr %memoryref_data123 release, align 8, !dbg !288, !tbaa !95, !alias.scope !97, !noalias !98
  br label %L299, !dbg !289

L299:                                             ; preds = %L120, %38
  %spec.select = phi i32 [ %21, %38 ], [ %45, %L120 ]
  call void @ijl_pop_handler_noexcept(ptr nonnull %current_task, i32 1), !dbg !128
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !128
  store volatile ptr null, ptr %0, align 16, !dbg !128
  %swap_atomicrmw = atomicrmw xchg ptr %13, i64 0 release, align 8, !dbg !290, !tbaa !238, !alias.scope !91, !noalias !92
  %.not230 = icmp eq i64 %swap_atomicrmw, 0, !dbg !295
  br i1 %.not230, label %L306, label %L308, !dbg !296

L306:                                             ; preds = %L299
  %"jl_global#2" = load ptr, ptr @"jl_global#2", align 8, !dbg !297, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2") #5, !dbg !297, !julia.reset_safe !10
  unreachable, !dbg !297

L308:                                             ; preds = %L299
  %ptls_load59 = load ptr, ptr %ptls_field, align 8, !dbg !298, !tbaa !15
  %finalizers_inhibited_ptr = getelementptr inbounds nuw i8, ptr %ptls_load59, i64 136, !dbg !298
  %finalizers_inhibited = load i32, ptr %finalizers_inhibited_ptr, align 4, !dbg !298
  %finalizers_inhibited_dec = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited, i32 1), !dbg !298
  store i32 %finalizers_inhibited_dec, ptr %finalizers_inhibited_ptr, align 4, !dbg !298
  %atomic_pointerref = load atomic i32, ptr @jl_gc_have_pending_finalizers.found.jit monotonic, align 8, !dbg !302, !tbaa !31, !alias.scope !33, !noalias !39
  %39 = icmp eq i32 %atomic_pointerref, 0, !dbg !304
  br i1 %39, label %common.ret, label %L316, !dbg !308

L316:                                             ; preds = %L308
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !309
  br label %common.ret, !dbg !310

L330:                                             ; preds = %catch_enter
  %"jl_global#2170" = load ptr, ptr @"jl_global#2", align 8, !dbg !311, !tbaa !19, !invariant.load !10, !nonnull !10
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#2170") #5, !dbg !311, !julia.reset_safe !10
  unreachable, !dbg !311

L332:                                             ; preds = %catch_enter
  %ptls_load174 = load ptr, ptr %ptls_field, align 8, !dbg !312, !tbaa !15
  %finalizers_inhibited_ptr175 = getelementptr inbounds nuw i8, ptr %ptls_load174, i64 136, !dbg !312
  %finalizers_inhibited176 = load i32, ptr %finalizers_inhibited_ptr175, align 4, !dbg !312
  %finalizers_inhibited_dec177 = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited176, i32 1), !dbg !312
  store i32 %finalizers_inhibited_dec177, ptr %finalizers_inhibited_ptr175, align 4, !dbg !312
  %atomic_pointerref182 = load atomic i32, ptr @jl_gc_have_pending_finalizers.found180.jit monotonic, align 8, !dbg !313, !tbaa !31, !alias.scope !33, !noalias !39
  %40 = icmp eq i32 %atomic_pointerref182, 0, !dbg !314
  br i1 %40, label %L345, label %L340, !dbg !315

L340:                                             ; preds = %L332
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !316
  br label %L345, !dbg !317

L345:                                             ; preds = %L340, %L332
  call swiftcc void @j_rethrow_0(ptr nonnull swiftself "gcstack" %pgcstack_arg) #5, !dbg !318
  unreachable, !dbg !318

fail:                                             ; preds = %L37
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !94
  unreachable, !dbg !94

pass:                                             ; preds = %L37
  %.size_ptr4 = getelementptr inbounds nuw i8, ptr %9, i64 16, !dbg !319
  %.size5.0.copyload = load i64, ptr %.size_ptr4, align 8, !dbg !319, !tbaa !79, !alias.scope !83, !noalias !84
  %41 = icmp ugt i64 %.size5.0.copyload, 4294967295, !dbg !320
  br i1 %41, label %L48, label %L52, !dbg !321

fail20:                                           ; preds = %L69
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !123
  unreachable, !dbg !123

pass21:                                           ; preds = %L69
  %gc_slot_addr_1 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 24
  store ptr %13, ptr %gc_slot_addr_1, align 8
  call swiftcc void @j_lock_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %13), !dbg !322
  store volatile ptr %13, ptr %0, align 16, !dbg !323
  call void @llvm.lifetime.start.p0(ptr nonnull %exception_handler), !dbg !324
  call void @ijl_enter_handler(ptr nonnull %current_task, ptr nonnull %exception_handler), !dbg !324
  %42 = call i32 @__sigsetjmp(ptr nonnull %exception_handler, i32 0) #8, !dbg !324
  %43 = icmp eq i32 %42, 0, !dbg !324
  br i1 %43, label %try, label %catch_enter, !dbg !324

try:                                              ; preds = %pass21
  %44 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 40, !dbg !324
  store ptr %exception_handler, ptr %44, align 8, !dbg !324
  %.size27.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !325, !tbaa !79, !alias.scope !83, !noalias !84
  %.not211 = icmp ugt i64 %.size27.0.copyload, %2, !dbg !328
  br i1 %.not211, label %L89, label %L86, !dbg !329

catch_enter:                                      ; preds = %pass21
  call void @ijl_pop_handler(ptr nonnull %current_task, i32 1), !dbg !324
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !324
  %phic.0.phic.0.phic.0.phic.0. = load volatile ptr, ptr %0, align 16, !dbg !330, !nonnull !10, !dereferenceable !78, !align !78
  store volatile ptr null, ptr %0, align 16, !dbg !330
  %swap_atomicrmw169 = atomicrmw xchg ptr %phic.0.phic.0.phic.0.phic.0., i64 0 release, align 8, !dbg !331, !tbaa !238, !alias.scope !91, !noalias !92
  %.not210 = icmp eq i64 %swap_atomicrmw169, 0, !dbg !332
  br i1 %.not210, label %L330, label %L332, !dbg !333

fail39:                                           ; preds = %L89
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !130
  unreachable, !dbg !130

pass40:                                           ; preds = %L89
  %.size_ptr41 = getelementptr inbounds nuw i8, ptr %14, i64 16, !dbg !334
  %.size42.0.copyload = load i64, ptr %.size_ptr41, align 8, !dbg !334, !tbaa !79, !alias.scope !83, !noalias !84
  %45 = trunc i64 %.size42.0.copyload to i32, !dbg !335
  %46 = icmp ugt i64 %.size42.0.copyload, 4294967295, !dbg !336
  br i1 %46, label %L100, label %L104, !dbg !337

emptymem:                                         ; preds = %L130
  %"jl_global#3" = load ptr, ptr @"jl_global#3", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !67, !align !78
  br label %retval, !dbg !172

pass64:                                           ; preds = %L130
  %47 = shl nuw nsw i64 %22, 3, !dbg !172
  %"+Core.GenericMemory#0" = load ptr, ptr @"+Core.GenericMemory#0", align 8, !dbg !172, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %gc_slot_addr_5266 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5266, align 8
  %ptls_field310 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !172
  %ptls_load311 = load ptr, ptr %ptls_field310, align 8, !dbg !172, !tbaa !15
  %"Memory{fqueue}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load311, i64 %47, ptr nonnull %"+Core.GenericMemory#0") #11, !dbg !172
  %48 = getelementptr inbounds nuw i8, ptr %"Memory{fqueue}[]", i64 8, !dbg !172
  %49 = load ptr, ptr %48, align 8, !dbg !172
  call void @llvm.memset.p0.i64(ptr align 8 %49, i8 0, i64 %47, i1 false), !dbg !172
  store i64 %22, ptr %"Memory{fqueue}[]", align 16, !dbg !172, !tbaa !242, !alias.scope !245, !noalias !246
  br label %retval, !dbg !172

retval:                                           ; preds = %pass64, %emptymem
  %50 = phi ptr [ %"Memory{fqueue}[]", %pass64 ], [ %"jl_global#3", %emptymem ], !dbg !172
  %memory_data_ptr = getelementptr inbounds nuw i8, ptr %50, i64 8, !dbg !338
  %memory_data = load ptr, ptr %memory_data_ptr, align 8, !dbg !338, !tbaa !250, !alias.scope !245, !noalias !246, !nonnull !10, !align !78
  %"+Core.Array#0" = load ptr, ptr @"+Core.Array#0", align 8, !dbg !340, !tbaa !19, !invariant.load !10, !nonnull !10, !dereferenceable !66, !align !67
  %gc_slot_addr_5267 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 56
  store ptr %14, ptr %gc_slot_addr_5267, align 8
  %gc_slot_addr_3268 = getelementptr inbounds nuw i8, ptr %gcframe12, i64 40
  store ptr %50, ptr %gc_slot_addr_3268, align 8
  %ptls_field314 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !340
  %ptls_load315 = load ptr, ptr %ptls_field314, align 8, !dbg !340, !tbaa !15
  %51 = ptrtoint ptr %"+Core.Array#0" to i64, !dbg !340
  %"new::Array" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load315, i32 600, i32 32, i64 %51) #11, !dbg !340
  store ptr %memory_data, ptr %"new::Array", align 8, !dbg !340, !tbaa !89, !alias.scope !91, !noalias !92
  %.repack216 = getelementptr inbounds nuw i8, ptr %"new::Array", i64 8, !dbg !340
  store ptr %50, ptr %.repack216, align 8, !dbg !340, !tbaa !89, !alias.scope !91, !noalias !92
  %"new::Array.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array", i64 16, !dbg !340
  store i64 %22, ptr %"new::Array.size_ptr", align 8, !dbg !340, !tbaa !79, !alias.scope !91, !noalias !92
  %.not218 = icmp eq i64 %.size42.0.copyload, 0, !dbg !341
  br i1 %.not218, label %L218, label %L146, !dbg !343
}
--- end of rings_size
--- LLVM IR of Base.Partr.sstates_size(Int64,)
; Function Signature: sstates_size(Int64)
define swiftcc void @julia_sstates_size_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, i64 signext %"n::Int64") local_unnamed_addr #0 !dbg !4 {
top:
  %gcframe5 = alloca [7 x ptr], align 16
  %0 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 16
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 16 dereferenceable(40) %0, i8 0, i64 40, i1 false), !tbaa !15
  store i64 20, ptr %gcframe5, align 16, !tbaa !15
  %frame.prev = getelementptr inbounds nuw i8, ptr %gcframe5, i64 8
  %task.gcstack = load ptr, ptr %pgcstack_arg, align 8
  store ptr %task.gcstack, ptr %frame.prev, align 8, !tbaa !15
  store ptr %gcframe5, ptr %pgcstack_arg, align 8
  %exception_handler = alloca [35 x i64], align 16
  %current_task = getelementptr inbounds i8, ptr %pgcstack_arg, i64 -192
  %ptls_field = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24
  %ptls_load = load ptr, ptr %ptls_field, align 8, !tbaa !15
  %safepoint_addr = getelementptr inbounds nuw i8, ptr %ptls_load, i64 16
  %safepoint = load atomic ptr, ptr %safepoint_addr monotonic, align 8, !tbaa !19, !invariant.load !9
  fence syncscope("singlethread") seq_cst
  %1 = load volatile i64, ptr %safepoint, align 8
  fence syncscope("singlethread") seq_cst
    #dbg_value(i64 %"n::Int64", !14, !DIExpression(), !21)
  %"jl_global#0" = load ptr, ptr @"jl_global#0", align 8, !dbg !22, !tbaa !19, !invariant.load !9, !nonnull !9, !dereferenceable !32, !align !33
  %.size_ptr = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 16, !dbg !22
  %.size.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !22, !tbaa !34, !alias.scope !39, !noalias !43
  %.not = icmp eq i64 %.size.0.copyload, 0, !dbg !47
  br i1 %.not, label %L11, label %L14, !dbg !48

L11:                                              ; preds = %top
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext 1) #4, !dbg !49, !julia.reset_safe !9
  unreachable, !dbg !49

L14:                                              ; preds = %top
  %memoryref_data = load ptr, ptr %"jl_global#0", align 8, !dbg !50, !tbaa !51, !alias.scope !53, !noalias !54, !align !33
  %2 = getelementptr inbounds nuw i8, ptr %"jl_global#0", i64 8, !dbg !50
  %3 = load atomic ptr, ptr %memoryref_data unordered, align 8, !dbg !55, !tbaa !56, !alias.scope !58, !noalias !59, !dereferenceable_or_null !32, !align !33
  %jl_undefref_exception = load ptr, ptr @jl_undefref_exception, align 8, !dbg !55, !tbaa !19, !invariant.load !9, !nonnull !9
  %.not179 = icmp eq ptr %3, null, !dbg !55
  br i1 %.not179, label %fail, label %pass, !dbg !55

common.ret:                                       ; preds = %L274, %L282, %pass
  %frame.prev291 = load ptr, ptr %frame.prev, align 8, !tbaa !15
  store ptr %frame.prev291, ptr %pgcstack_arg, align 8, !tbaa !15
  ret void, !dbg !60

L23:                                              ; preds = %pass
  %"jl_global#1" = load ptr, ptr @"jl_global#1", align 8, !dbg !61, !tbaa !19, !invariant.load !9, !nonnull !9, !dereferenceable !33, !align !33
  call swiftcc void @j_lock_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#1"), !dbg !61
  store volatile ptr %"jl_global#1", ptr %0, align 16, !dbg !65
  call void @llvm.lifetime.start.p0(ptr nonnull %exception_handler), !dbg !66
  call void @ijl_enter_handler(ptr nonnull %current_task, ptr nonnull %exception_handler), !dbg !66
  %4 = call i32 @__sigsetjmp(ptr nonnull %exception_handler, i32 0) #7, !dbg !66
  %5 = icmp eq i32 %4, 0, !dbg !66
  br i1 %5, label %try, label %catch_enter, !dbg !66

L36:                                              ; preds = %try
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext 1) #4, !dbg !67, !julia.reset_safe !9
  unreachable, !dbg !67

L39:                                              ; preds = %try
  %memoryref_data15 = load ptr, ptr %"jl_global#0", align 8, !dbg !72, !tbaa !51, !alias.scope !53, !noalias !54, !align !33
  %6 = load atomic ptr, ptr %memoryref_data15 unordered, align 8, !dbg !73, !tbaa !56, !alias.scope !58, !noalias !59, !dereferenceable_or_null !32, !align !33
  %.not183 = icmp eq ptr %6, null, !dbg !73
  br i1 %.not183, label %fail21, label %pass22, !dbg !73

L47:                                              ; preds = %pass22
  %memorynew_empty = icmp eq i64 %"n::Int64", 0, !dbg !74
  br i1 %memorynew_empty, label %emptymem, label %nonemptymem, !dbg !74

L56:                                              ; preds = %retval
  %7 = icmp slt i64 %.size31.0.copyload, 1, !dbg !80
  br i1 %7, label %L127, label %L60, !dbg !95

L60:                                              ; preds = %L56
  br i1 %memorynew_empty, label %L75, label %L68, !dbg !96

L68:                                              ; preds = %L60
  %.not189 = icmp samesign ugt i64 %.size31.0.copyload, %"n::Int64", !dbg !98
  %gc_slot_addr_2236 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 32
  br i1 %.not189, label %L77, label %L121, !dbg !101

L75:                                              ; preds = %L60
  store ptr null, ptr %gc_slot_addr_3245, align 8, !dbg !102
  store ptr null, ptr %gc_slot_addr_4244, align 16, !dbg !102
  %gc_slot_addr_2 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 32
  store ptr %"new::Array", ptr %gc_slot_addr_2, align 16
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext 1) #4, !dbg !102, !julia.reset_safe !9
  unreachable, !dbg !102

L77:                                              ; preds = %L68
  %8 = add nuw nsw i64 %"n::Int64", 1, !dbg !103
  store ptr null, ptr %gc_slot_addr_3245, align 8, !dbg !105
  store ptr null, ptr %gc_slot_addr_4244, align 16, !dbg !105
  store ptr %"new::Array", ptr %gc_slot_addr_2236, align 16
  call swiftcc void @j_throw_boundserror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %8) #4, !dbg !105, !julia.reset_safe !9
  unreachable, !dbg !105

L121:                                             ; preds = %L68
  %9 = getelementptr inbounds nuw i8, ptr %6, i64 8, !dbg !106
  %memoryref_mem139 = load ptr, ptr %9, align 8, !dbg !106, !tbaa !51, !alias.scope !53, !noalias !54, !dereferenceable_or_null !107, !align !33
  %memoryref_data138 = load ptr, ptr %6, align 8, !dbg !106, !tbaa !51, !alias.scope !53, !noalias !54, !align !33
  store ptr %"new::Array", ptr %gc_slot_addr_2236, align 16
  %gc_slot_addr_1 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 24
  store ptr %memoryref_mem139, ptr %gc_slot_addr_1, align 8
  call void @jlplt_jl_genericmemory_copyto_0_got.jit(ptr nonnull %30, ptr nonnull %memory_data, ptr %memoryref_mem139, ptr %memoryref_data138, i64 %.size31.0.copyload), !dbg !108
  %.size33.0.copyload.pre = load i64, ptr %.size_ptr23, align 8, !dbg !112, !tbaa !34, !alias.scope !39, !noalias !43
  br label %L132, !dbg !114

L127:                                             ; preds = %L56
  %"jl_global#5" = load ptr, ptr @"jl_global#5", align 8, !dbg !115, !tbaa !19, !invariant.load !9, !nonnull !9
  store ptr null, ptr %gc_slot_addr_3245, align 8, !dbg !115
  store ptr null, ptr %gc_slot_addr_4244, align 16, !dbg !115
  call swiftcc void @j__throw_argerror_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#5") #4, !dbg !115, !julia.reset_safe !9
  unreachable, !dbg !115

L132:                                             ; preds = %L121, %retval
  %.size33.0.copyload = phi i64 [ %.size33.0.copyload.pre, %L121 ], [ 0, %retval ], !dbg !112
  %10 = add i64 %.size33.0.copyload, 1, !dbg !116
  %.not190 = icmp sgt i64 %10, %"n::Int64", !dbg !117
  %value_phi = select i1 %.not190, i64 %.size33.0.copyload, i64 %"n::Int64", !dbg !127
  %.not191 = icmp slt i64 %value_phi, %10, !dbg !128
  br i1 %.not191, label %L250, label %L152.preheader, !dbg !134

L152.preheader:                                   ; preds = %L132
  %"+Core.GenericMemory#1" = load ptr, ptr @"+Core.GenericMemory#1", align 8, !nonnull !9, !align !107
  %"jl_global#3" = load ptr, ptr @"jl_global#3", align 8, !nonnull !9, !align !33
  %"+Core.Array#1" = load ptr, ptr @"+Core.Array#1", align 8, !nonnull !9, !align !107
  %"+Main.Base.Partr.sstate#0" = load ptr, ptr @"+Main.Base.Partr.sstate#0", align 8, !nonnull !9, !align !107
  br label %L152, !dbg !135

L152:                                             ; preds = %L152.preheader, %20
  %value_phi37 = phi i64 [ %21, %20 ], [ %10, %L152.preheader ]
  %atomic_pointerref = load atomic i32, ptr @jl_n_threads.found.jit acquire, align 16, !dbg !144, !tbaa !152, !alias.scope !153, !noalias !154
  %11 = sext i32 %atomic_pointerref to i64, !dbg !155
  %12 = icmp sgt i32 %atomic_pointerref, 0, !dbg !159
  %.neg = sext i1 %12 to i64, !dbg !166
  %13 = add nsw i64 %.neg, %11, !dbg !173
  %14 = sdiv i64 %13, 64, !dbg !176
  %15 = zext i1 %12 to i64, !dbg !178
  %16 = add nsw i64 %14, %15, !dbg !184
  %memorynew_empty39 = icmp eq i64 %16, 0, !dbg !135
  br i1 %memorynew_empty39, label %retval45, label %nonemptymem41, !dbg !135

L217:                                             ; preds = %L186.preheader, %retval45
  store ptr %"new::Array53", ptr %gc_slot_addr_1248, align 8
  %17 = ptrtoint ptr %"+Main.Base.Partr.sstate#0" to i64, !dbg !186
  %"new::sstate" = call noalias nonnull align 8 dereferenceable(136) ptr @ijl_gc_small_alloc(ptr %ptls_load283, i32 936, i32 144, i64 %17) #9, !dbg !186
  %18 = getelementptr inbounds nuw i8, ptr %"new::sstate", i64 32, !dbg !186
  store ptr null, ptr %18, align 8, !dbg !186
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(32) %"new::sstate", i8 0, i64 32, i1 false), !dbg !186
  store atomic ptr %"new::Array53", ptr %18 release, align 8, !dbg !186, !tbaa !187, !alias.scope !53, !noalias !54
  %"new::sstate.pad_ptr" = getelementptr inbounds nuw i8, ptr %"new::sstate", i64 40, !dbg !186
  call void @llvm.memset.p0.i64(ptr noundef nonnull align 8 dereferenceable(96) %"new::sstate.pad_ptr", i8 0, i64 96, i1 false), !dbg !186
  %19 = add i64 %value_phi37, -1, !dbg !189
  %"new::Array.size.0.copyload" = load i64, ptr %"new::Array.size_ptr", align 8, !dbg !195, !tbaa !34, !alias.scope !39, !noalias !43
  %.not196 = icmp ult i64 %19, %"new::Array.size.0.copyload", !dbg !197
  br i1 %.not196, label %L232, label %L229, !dbg !198

L229:                                             ; preds = %L217
  store ptr null, ptr %gc_slot_addr_1248, align 8, !dbg !199
  call swiftcc void @j__throw_boundserror_indices_1(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"new::Array", i64 signext %value_phi37) #4, !dbg !199, !julia.reset_safe !9
  unreachable, !dbg !199

L232:                                             ; preds = %L217
  %memoryref_data80 = load ptr, ptr %"new::Array", align 8, !dbg !200, !tbaa !51, !alias.scope !53, !noalias !54, !align !33
  %memoryref_mem88 = load ptr, ptr %.repack185, align 8, !dbg !200, !tbaa !51, !alias.scope !53, !noalias !54, !dereferenceable_or_null !107, !align !33
  %memoryref_byteoffset83 = shl i64 %19, 3, !dbg !204
  %memoryref_data87 = getelementptr inbounds i8, ptr %memoryref_data80, i64 %memoryref_byteoffset83, !dbg !205
  %memoryref_mem88.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem88, i64 -8, !dbg !205
  %memoryref_mem88.tag = load atomic volatile i64, ptr %memoryref_mem88.tag_addr unordered, align 8, !dbg !205, !tbaa !206, !range !208
  %parent_bits = and i64 %memoryref_mem88.tag, 3, !dbg !205
  %parent_old_marked = icmp eq i64 %parent_bits, 3, !dbg !205
  br i1 %parent_old_marked, label %may_trigger_wb, label %20, !dbg !205

may_trigger_wb:                                   ; preds = %L232
  %parent_threshold = and i64 %memoryref_mem88.tag, 4, !dbg !205
  %"new::sstate.tag_addr" = getelementptr inbounds i8, ptr %"new::sstate", i64 -8, !dbg !205
  %"new::sstate.tag" = load atomic volatile i64, ptr %"new::sstate.tag_addr" unordered, align 8, !dbg !205, !tbaa !206, !range !208
  %child_level = and i64 %"new::sstate.tag", 9, !dbg !205
  %should_trigger_wb.not = icmp samesign ugt i64 %child_level, %parent_threshold, !dbg !205
  br i1 %should_trigger_wb.not, label %20, label %trigger_wb, !dbg !205, !prof !209

trigger_wb:                                       ; preds = %may_trigger_wb
  call void @ijl_gc_queue_root(ptr %memoryref_mem88), !dbg !205
  br label %20, !dbg !205

20:                                               ; preds = %trigger_wb, %may_trigger_wb, %L232
  store atomic ptr %"new::sstate", ptr %memoryref_data87 release, align 8, !dbg !205, !tbaa !56, !alias.scope !58, !noalias !59
  %.not197 = icmp eq i64 %value_phi37, %value_phi, !dbg !210
  %21 = add i64 %value_phi37, 1, !dbg !215
  br i1 %.not197, label %L250, label %L152, !dbg !216

L250:                                             ; preds = %20, %L132
  %.size94.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !217, !tbaa !34, !alias.scope !39, !noalias !43
  %.not198 = icmp eq i64 %.size94.0.copyload, 0, !dbg !223
  br i1 %.not198, label %L258, label %L261, !dbg !224

L258:                                             ; preds = %L250
  call swiftcc void @j__throw_boundserror_indices_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#0", i64 signext 1) #4, !dbg !225, !julia.reset_safe !9
  unreachable, !dbg !225

L261:                                             ; preds = %L250
  %memoryref_data98 = load ptr, ptr %"jl_global#0", align 8, !dbg !226, !tbaa !51, !alias.scope !53, !noalias !54, !align !33
  %memoryref_mem104 = load ptr, ptr %2, align 8, !dbg !226, !tbaa !51, !alias.scope !53, !noalias !54, !dereferenceable_or_null !107, !align !33
  %memoryref_mem104.tag_addr = getelementptr inbounds i8, ptr %memoryref_mem104, i64 -8, !dbg !228
  %memoryref_mem104.tag = load atomic volatile i64, ptr %memoryref_mem104.tag_addr unordered, align 8, !dbg !228, !tbaa !206, !range !208
  %parent_bits284 = and i64 %memoryref_mem104.tag, 3, !dbg !228
  %parent_old_marked285 = icmp eq i64 %parent_bits284, 3, !dbg !228
  br i1 %parent_old_marked285, label %may_trigger_wb286, label %22, !dbg !228

may_trigger_wb286:                                ; preds = %L261
  %parent_threshold287 = and i64 %memoryref_mem104.tag, 4, !dbg !228
  %"new::Array.tag_addr" = getelementptr inbounds i8, ptr %"new::Array", i64 -8, !dbg !228
  %"new::Array.tag" = load atomic volatile i64, ptr %"new::Array.tag_addr" unordered, align 8, !dbg !228, !tbaa !206, !range !208
  %child_level288 = and i64 %"new::Array.tag", 9, !dbg !228
  %should_trigger_wb289.not = icmp samesign ugt i64 %child_level288, %parent_threshold287, !dbg !228
  br i1 %should_trigger_wb289.not, label %22, label %trigger_wb290, !dbg !228, !prof !209

trigger_wb290:                                    ; preds = %may_trigger_wb286
  call void @ijl_gc_queue_root(ptr %memoryref_mem104), !dbg !228
  br label %22, !dbg !228

22:                                               ; preds = %trigger_wb290, %may_trigger_wb286, %L261
  store atomic ptr %"new::Array", ptr %memoryref_data98 release, align 8, !dbg !228, !tbaa !56, !alias.scope !58, !noalias !59
  br label %L267, !dbg !229

L267:                                             ; preds = %22, %pass22
  call void @ijl_pop_handler_noexcept(ptr nonnull %current_task, i32 1), !dbg !230
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !230
  store volatile ptr null, ptr %0, align 16, !dbg !230
  %swap_atomicrmw = atomicrmw xchg ptr %"jl_global#1", i64 0 release, align 8, !dbg !231, !tbaa !187, !alias.scope !53, !noalias !54
  %.not199 = icmp eq i64 %swap_atomicrmw, 0, !dbg !237
  br i1 %.not199, label %L272, label %L274, !dbg !238

L272:                                             ; preds = %L267
  %"jl_global#4" = load ptr, ptr @"jl_global#4", align 8, !dbg !239, !tbaa !19, !invariant.load !9, !nonnull !9
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#4") #4, !dbg !239, !julia.reset_safe !9
  unreachable, !dbg !239

L274:                                             ; preds = %L267
  %ptls_load110 = load ptr, ptr %ptls_field, align 8, !dbg !240, !tbaa !15
  %finalizers_inhibited_ptr = getelementptr inbounds nuw i8, ptr %ptls_load110, i64 136, !dbg !240
  %finalizers_inhibited = load i32, ptr %finalizers_inhibited_ptr, align 4, !dbg !240
  %finalizers_inhibited_dec = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited, i32 1), !dbg !240
  store i32 %finalizers_inhibited_dec, ptr %finalizers_inhibited_ptr, align 4, !dbg !240
  %atomic_pointerref114 = load atomic i32, ptr @jl_gc_have_pending_finalizers.found.jit monotonic, align 8, !dbg !244, !tbaa !152, !alias.scope !153, !noalias !154
  %23 = icmp eq i32 %atomic_pointerref114, 0, !dbg !246
  br i1 %23, label %common.ret, label %L282, !dbg !250

L282:                                             ; preds = %L274
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !251
  br label %common.ret, !dbg !252

L292:                                             ; preds = %catch_enter
  %"jl_global#4156" = load ptr, ptr @"jl_global#4", align 8, !dbg !253, !tbaa !19, !invariant.load !9, !nonnull !9
  call swiftcc void @j_error_0(ptr nonnull swiftself "gcstack" %pgcstack_arg, ptr nonnull %"jl_global#4156") #4, !dbg !253, !julia.reset_safe !9
  unreachable, !dbg !253

L294:                                             ; preds = %catch_enter
  %ptls_load160 = load ptr, ptr %ptls_field, align 8, !dbg !254, !tbaa !15
  %finalizers_inhibited_ptr161 = getelementptr inbounds nuw i8, ptr %ptls_load160, i64 136, !dbg !254
  %finalizers_inhibited162 = load i32, ptr %finalizers_inhibited_ptr161, align 4, !dbg !254
  %finalizers_inhibited_dec163 = call i32 @llvm.usub.sat.i32(i32 %finalizers_inhibited162, i32 1), !dbg !254
  store i32 %finalizers_inhibited_dec163, ptr %finalizers_inhibited_ptr161, align 4, !dbg !254
  %atomic_pointerref168 = load atomic i32, ptr @jl_gc_have_pending_finalizers.found166.jit monotonic, align 8, !dbg !255, !tbaa !152, !alias.scope !153, !noalias !154
  %24 = icmp eq i32 %atomic_pointerref168, 0, !dbg !256
  br i1 %24, label %L307, label %L302, !dbg !257

L302:                                             ; preds = %L294
  call void @jlplt_jl_gc_run_pending_finalizers_0_got.jit(ptr null), !dbg !258
  br label %L307, !dbg !259

L307:                                             ; preds = %L302, %L294
  call swiftcc void @j_rethrow_0(ptr nonnull swiftself "gcstack" %pgcstack_arg) #4, !dbg !260
  unreachable, !dbg !260

fail:                                             ; preds = %L14
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !55
  unreachable, !dbg !55

pass:                                             ; preds = %L14
  %.size_ptr3 = getelementptr inbounds nuw i8, ptr %3, i64 16, !dbg !261
  %.size4.0.copyload = load i64, ptr %.size_ptr3, align 8, !dbg !261, !tbaa !34, !alias.scope !39, !noalias !43
  %.not180 = icmp sgt i64 %"n::Int64", %.size4.0.copyload, !dbg !262
  br i1 %.not180, label %L23, label %common.ret, !dbg !264

try:                                              ; preds = %L23
  %25 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 40, !dbg !66
  store ptr %exception_handler, ptr %25, align 8, !dbg !66
  %.size11.0.copyload = load i64, ptr %.size_ptr, align 8, !dbg !265, !tbaa !34, !alias.scope !39, !noalias !43
  %.not182 = icmp eq i64 %.size11.0.copyload, 0, !dbg !268
  br i1 %.not182, label %L36, label %L39, !dbg !269

catch_enter:                                      ; preds = %L23
  call void @ijl_pop_handler(ptr nonnull %current_task, i32 1), !dbg !66
  call void @llvm.lifetime.end.p0(ptr nonnull %exception_handler), !dbg !66
  %phic.0.phic.0.phic.0.phic.0. = load volatile ptr, ptr %0, align 16, !dbg !270, !nonnull !9, !dereferenceable !33, !align !33
  store volatile ptr null, ptr %0, align 16, !dbg !270
  %swap_atomicrmw155 = atomicrmw xchg ptr %phic.0.phic.0.phic.0.phic.0., i64 0 release, align 8, !dbg !271, !tbaa !187, !alias.scope !53, !noalias !54
  %.not181 = icmp eq i64 %swap_atomicrmw155, 0, !dbg !272
  br i1 %.not181, label %L292, label %L294, !dbg !273

fail21:                                           ; preds = %L39
  call void @ijl_throw(ptr nonnull %jl_undefref_exception), !dbg !73
  unreachable, !dbg !73

pass22:                                           ; preds = %L39
  %.size_ptr23 = getelementptr inbounds nuw i8, ptr %6, i64 16, !dbg !274
  %.size24.0.copyload = load i64, ptr %.size_ptr23, align 8, !dbg !274, !tbaa !34, !alias.scope !39, !noalias !43
  %.not184 = icmp slt i64 %.size24.0.copyload, %"n::Int64", !dbg !276
  br i1 %.not184, label %L47, label %L267, !dbg !277

emptymem:                                         ; preds = %L47
  %"jl_global#2" = load ptr, ptr @"jl_global#2", align 8, !dbg !74, !tbaa !19, !invariant.load !9, !nonnull !9, !dereferenceable !107, !align !33
  br label %retval, !dbg !74

nonemptymem:                                      ; preds = %L47
  %26 = icmp ult i64 %"n::Int64", 1152921504606846976, !dbg !74
  br i1 %26, label %pass26, label %fail25, !dbg !74

fail25:                                           ; preds = %nonemptymem
  call void @jl_argument_error(ptr nonnull @"_j_str_invalid GenericMemory siz...#1"), !dbg !74
  unreachable, !dbg !74

pass26:                                           ; preds = %nonemptymem
  %27 = shl nuw nsw i64 %"n::Int64", 3, !dbg !74
  %"+Core.GenericMemory#0" = load ptr, ptr @"+Core.GenericMemory#0", align 8, !dbg !74, !tbaa !19, !invariant.load !9, !nonnull !9, !dereferenceable !278, !align !107
  %gc_slot_addr_4243 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 48
  store ptr %6, ptr %gc_slot_addr_4243, align 16
  %ptls_field271 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !74
  %ptls_load272 = load ptr, ptr %ptls_field271, align 8, !dbg !74, !tbaa !15
  %"Memory{sstate}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load272, i64 %27, ptr nonnull %"+Core.GenericMemory#0") #9, !dbg !74
  %28 = getelementptr inbounds nuw i8, ptr %"Memory{sstate}[]", i64 8, !dbg !74
  %29 = load ptr, ptr %28, align 8, !dbg !74
  call void @llvm.memset.p0.i64(ptr align 8 %29, i8 0, i64 %27, i1 false), !dbg !74
  store i64 %"n::Int64", ptr %"Memory{sstate}[]", align 16, !dbg !74, !tbaa !279, !alias.scope !282, !noalias !283
  br label %retval, !dbg !74

retval:                                           ; preds = %pass26, %emptymem
  %30 = phi ptr [ %"Memory{sstate}[]", %pass26 ], [ %"jl_global#2", %emptymem ], !dbg !74
  %memory_data_ptr = getelementptr inbounds nuw i8, ptr %30, i64 8, !dbg !284
  %memory_data = load ptr, ptr %memory_data_ptr, align 8, !dbg !284, !tbaa !287, !alias.scope !282, !noalias !283, !nonnull !9, !align !33
  %"+Core.Array#0" = load ptr, ptr @"+Core.Array#0", align 8, !dbg !289, !tbaa !19, !invariant.load !9, !nonnull !9, !dereferenceable !278, !align !107
  %gc_slot_addr_4244 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 48
  store ptr %6, ptr %gc_slot_addr_4244, align 16
  %gc_slot_addr_3245 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 40
  store ptr %30, ptr %gc_slot_addr_3245, align 8
  %ptls_field275 = getelementptr inbounds nuw i8, ptr %pgcstack_arg, i64 24, !dbg !289
  %ptls_load276 = load ptr, ptr %ptls_field275, align 8, !dbg !289, !tbaa !15
  %31 = ptrtoint ptr %"+Core.Array#0" to i64, !dbg !289
  %"new::Array" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load276, i32 600, i32 32, i64 %31) #9, !dbg !289
  store ptr %memory_data, ptr %"new::Array", align 8, !dbg !289, !tbaa !51, !alias.scope !53, !noalias !54
  %.repack185 = getelementptr inbounds nuw i8, ptr %"new::Array", i64 8, !dbg !289
  store ptr %30, ptr %.repack185, align 8, !dbg !289, !tbaa !51, !alias.scope !53, !noalias !54
  %"new::Array.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array", i64 16, !dbg !289
  store i64 %"n::Int64", ptr %"new::Array.size_ptr", align 8, !dbg !289, !tbaa !34, !alias.scope !53, !noalias !54
  %.size31.0.copyload = load i64, ptr %.size_ptr23, align 8, !dbg !290, !tbaa !34, !alias.scope !39, !noalias !43
  %.not187 = icmp eq i64 %.size31.0.copyload, 0, !dbg !291
  br i1 %.not187, label %L132, label %L56, !dbg !293

nonemptymem41:                                    ; preds = %L152
  %32 = icmp sgt i64 %16, -1, !dbg !135
  br i1 %32, label %pass43, label %fail42, !dbg !135

fail42:                                           ; preds = %nonemptymem41
  call void @jl_argument_error(ptr nonnull @"_j_str_invalid GenericMemory siz...#1"), !dbg !135
  unreachable, !dbg !135

pass43:                                           ; preds = %nonemptymem41
  %33 = shl nuw nsw i64 %16, 3, !dbg !135
  %gc_slot_addr_2246 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 32
  store ptr %"new::Array", ptr %gc_slot_addr_2246, align 16
  %ptls_load279 = load ptr, ptr %ptls_field275, align 8, !dbg !135, !tbaa !15
  %"Memory{UInt64}[]" = call noalias nonnull align 16 dereferenceable(16) ptr @jl_alloc_genericmemory_unchecked(ptr %ptls_load279, i64 %33, ptr nonnull %"+Core.GenericMemory#1") #9, !dbg !135
  store i64 %16, ptr %"Memory{UInt64}[]", align 16, !dbg !135, !tbaa !279, !alias.scope !282, !noalias !283
  br label %retval45, !dbg !135

retval45:                                         ; preds = %L152, %pass43
  %34 = phi ptr [ %"Memory{UInt64}[]", %pass43 ], [ %"jl_global#3", %L152 ], !dbg !135
  %memory_data_ptr46 = getelementptr inbounds nuw i8, ptr %34, i64 8, !dbg !294
  %memory_data47 = load ptr, ptr %memory_data_ptr46, align 8, !dbg !294, !tbaa !287, !alias.scope !282, !noalias !283, !nonnull !9, !align !33
  %gc_slot_addr_2247 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 32
  store ptr %"new::Array", ptr %gc_slot_addr_2247, align 16
  %gc_slot_addr_1248 = getelementptr inbounds nuw i8, ptr %gcframe5, i64 24
  store ptr %34, ptr %gc_slot_addr_1248, align 8
  %ptls_load283 = load ptr, ptr %ptls_field275, align 8, !dbg !296, !tbaa !15
  %35 = ptrtoint ptr %"+Core.Array#1" to i64, !dbg !296
  %"new::Array53" = call noalias nonnull align 8 dereferenceable(24) ptr @ijl_gc_small_alloc(ptr %ptls_load283, i32 600, i32 32, i64 %35) #9, !dbg !296
  store ptr %memory_data47, ptr %"new::Array53", align 8, !dbg !296, !tbaa !51, !alias.scope !53, !noalias !54
  %.repack192 = getelementptr inbounds nuw i8, ptr %"new::Array53", i64 8, !dbg !296
  store ptr %34, ptr %.repack192, align 8, !dbg !296, !tbaa !51, !alias.scope !53, !noalias !54
  %"new::Array53.size_ptr" = getelementptr inbounds nuw i8, ptr %"new::Array53", i64 16, !dbg !296
  store i64 %16, ptr %"new::Array53.size_ptr", align 8, !dbg !296, !tbaa !34, !alias.scope !53, !noalias !54
  br i1 %memorynew_empty39, label %L217, label %L186.preheader, !dbg !297

L186.preheader:                                   ; preds = %retval45
  %36 = shl nuw nsw i64 %16, 3, !dbg !302
  call void @llvm.memset.p0.i64(ptr nonnull align 8 %memory_data47, i8 0, i64 %36, i1 false), !dbg !306, !tbaa !187, !alias.scope !58, !noalias !59
  br label %L217, !dbg !186
}
--- end of sstates_size
