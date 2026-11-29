	push	rbp
	mov	rbp, rsp
	push	r15
	push	r14
	push	r13
	push	r12
	push	rbx
	sub	rsp, 504
	vxorps	xmm0, xmm0, xmm0
	vmovups	ymmword ptr [rbp - 96], ymm0
	vmovups	ymmword ptr [rbp - 112], ymm0
	lea	r14, [rip + 4557599]            # literal pool symbol address: __TMC_LIST__
	mov	ebx, edi
	mov	qword ptr [rbp - 128], 24
	mov	rax, qword ptr [r13]
	mov	qword ptr [rbp - 120], rax
	lea	rax, [rbp - 128]
	mov	qword ptr [r13], rax
	mov	rax, qword ptr [r13 + 24]
	mov	rax, qword ptr [rax + 16]
	mov	rax, qword ptr [rax]
	movabs	r15, 147254304
	mov	rax, qword ptr [r14 + r15]
	test	rax, rax
	jne	L134
	movabs	rsi, -71638134
	add	rsi, r14
	mov	rdx, qword ptr [rip + 4553371]
	mov	edi, 2
	vzeroupper
	call	__umodti3
	mov	qword ptr [r14 + r15], rax
L134:
	mov	rax, qword ptr [rax]
	movsx	r12, bl
	mov	eax, dword ptr [rax + 4*r12]
	movsxd	rdx, eax
	cmp	rdx, rax
	jne	L1747
	mov	ecx, eax
	lea	rsi, [r12 + 1]
	cmp	eax, 2
	mov	eax, 1
	cmovae	eax, ecx
	movabs	rcx, 147231200
	mov	rdi, qword ptr [r14 + rcx]
	cmp	qword ptr [rdi + 16], r12
	jbe	L1787
	mov	rcx, qword ptr [rdi]
	mov	rcx, qword ptr [rcx + 8*r12]
	mov	rdx, qword ptr [rip + 4553251]
	mov	rbx, qword ptr [rdx]
	test	rcx, rcx
	je	L1795
	mov	rdx, qword ptr [rcx + 16]
	mov	rcx, rdx
	shr	rcx, 32
	jne	L1806
	add	eax, eax
	cmp	eax, edx
	mov	eax, edx
	jbe	L1136
	mov	qword ptr [rbp - 144], rdi
	movabs	rax, 147275096
	mov	rdi, qword ptr [r14 + rax]
	cmp	qword ptr [rdi + 16], r12
	jbe	L1846
	mov	qword ptr [rbp - 152], rsi
	mov	rax, qword ptr [rdi]
	mov	r14, qword ptr [rax + 8*r12]
	test	r14, r14
	je	L1854
	lea	r15, [r13 - 192]
	mov	qword ptr [rbp - 104], r14
	mov	rdi, r14
	vzeroupper
	call	lock
	mov	qword ptr [rbp - 264], r14
	mov	qword ptr [rbp - 112], r14
	lea	r14, [rbp - 544]
	mov	qword ptr [rbp - 136], r15
	mov	rdi, r15
	mov	rsi, r14
	call	__umodti3
	mov	rdi, r14
	xor	esi, esi
	call	__umodti3
	test	eax, eax
	jne	L1865
	mov	qword ptr [r13 + 40], r14
	mov	rdi, qword ptr [rbp - 144]
	cmp	qword ptr [rdi + 16], r12
	movabs	r15, 147254304
	jbe	L1936
	mov	rax, qword ptr [rdi]
	mov	qword ptr [rbp - 160], r12
	mov	r12, qword ptr [rax + 8*r12]
	test	r12, r12
	je	L1948
	mov	rbx, qword ptr [r12 + 16]
	mov	rax, rbx
	shr	rax, 32
	jne	L1956
	lea	rax, [rip + 4557177]            # literal pool symbol address: __TMC_LIST__
	mov	rax, qword ptr [rax + r15]
	test	rax, rax
	jne	L517
	mov	qword ptr [rbp - 72], r12
	movabs	rsi, -71638134
	lea	r14, [rip + 4557147]            # literal pool symbol address: __TMC_LIST__
	add	rsi, r14
	mov	rdx, qword ptr [rip + 4552985]
	mov	edi, 2
	call	__umodti3
	mov	qword ptr [r14 + r15], rax
L517:
	mov	rax, qword ptr [rax]
	mov	rcx, qword ptr [rbp - 160]
	mov	eax, dword ptr [rax + 4*rcx]
	movsxd	rdx, eax
	cmp	rdx, rax
	jne	L2003
	mov	ecx, eax
	mov	eax, ebx
	cmp	ecx, 2
	mov	edx, 1
	cmovae	edx, ecx
	mov	ecx, edx
	add	ecx, edx
	cmp	ecx, ebx
	jbe	L670
	add	ecx, eax
	mov	dword ptr [rbp - 60], ecx
	mov	ebx, ecx
	mov	qword ptr [rbp - 56], r13
	mov	qword ptr [rbp - 192], rbx
	je	L684
	lea	rsi, [8*rbx]
	mov	qword ptr [rbp - 168], rsi
	movabs	rax, 147228088
	lea	r15, [rip + 4557023]            # literal pool symbol address: __TMC_LIST__
	mov	rdx, qword ptr [r15 + rax]
	mov	qword ptr [rbp - 72], r12
	mov	rdi, qword ptr [r13 + 24]
	call	__umodti3
	mov	r14, rax
	mov	r13, rax
	mov	rdi, qword ptr [rax + 8]
	xor	esi, esi
	mov	rdx, qword ptr [rbp - 168]
	call	__umodti3
	mov	qword ptr [r14], rbx
	mov	rbx, r13
	mov	r13, qword ptr [rbp - 56]
	jmp	L705
L670:
	mov	ebx, eax
	lea	r15, [rip + 4556961]            # literal pool symbol address: __TMC_LIST__
	jmp	L977
L684:
	movabs	rax, 147298248
	lea	r15, [rip + 4556939]            # literal pool symbol address: __TMC_LIST__
	mov	rbx, qword ptr [r15 + rax]
L705:
	mov	r14, qword ptr [rbx + 8]
	movabs	rax, 147249056
	mov	rcx, qword ptr [r15 + rax]
	mov	qword ptr [rbp - 72], r12
	mov	qword ptr [rbp - 88], rbx
	mov	rdi, qword ptr [r13 + 24]
	mov	esi, 600
	mov	edx, 32
	call	__umodti3
	mov	r9, rax
	mov	qword ptr [rax], r14
	mov	qword ptr [rax + 8], rbx
	mov	r15, qword ptr [rbp - 192]
	mov	qword ptr [rax + 16], r15
	mov	r8, qword ptr [r12 + 16]
	test	r8, r8
	je	L865
	jle	L2149
	cmp	dword ptr [rbp - 60], 0
	je	L2191
	cmp	r8, r15
	ja	L2224
	mov	rcx, qword ptr [r12]
	mov	rdx, qword ptr [r12 + 8]
	movabs	rax, 147296104
	lea	rsi, [rip + 4556808]            # literal pool symbol address: __TMC_LIST__
	mov	rax, qword ptr [rsi + rax]
	mov	qword ptr [rbp - 80], r9
	mov	qword ptr [rbp - 96], rdx
	mov	rdi, rbx
	mov	rsi, r14
	mov	rbx, r9
	call	rax
	mov	r9, rbx
	mov	rax, qword ptr [r12 + 16]
	jmp	L867
L865:
	xor	eax, eax
L867:
	lea	rcx, [rax + 1]
	cmp	rcx, r15
	mov	rdx, r15
	cmovg	rdx, rax
	mov	qword ptr [rbp - 256], rdx
	cmp	rdx, rcx
	jge	L1165
L897:
	mov	r14, qword ptr [rbp - 160]
	mov	rdi, qword ptr [rbp - 144]
	cmp	qword ptr [rdi + 16], r14
	jbe	L2133
	mov	rbx, qword ptr [rdi]
	mov	rdi, qword ptr [rdi + 8]
	mov	rax, qword ptr [rdi - 8]
	mov	ecx, eax
	not	ecx
	test	cl, 3
	mov	r13, qword ptr [rbp - 56]
	lea	r15, [rip + 4556690]            # literal pool symbol address: __TMC_LIST__
	jne	L970
	and	eax, 4
	mov	rcx, qword ptr [r9 - 8]
	and	ecx, 9
	cmp	ecx, eax
	jbe	L1708
L970:
	mov	qword ptr [rbx + 8*r14], r9
	mov	ebx, dword ptr [rbp - 60]
L977:
	mov	rdi, qword ptr [rbp - 136]
	mov	esi, 1
	call	__umodti3
	mov	qword ptr [rbp - 112], 0
	xor	eax, eax
	mov	ecx, eax
	mov	rdx, qword ptr [rbp - 264]
	xchg	qword ptr [rdx], rcx
	test	rcx, rcx
	je	L2047
	mov	rcx, qword ptr [r13 + 24]
	mov	edx, dword ptr [rcx + 136]
	sub	edx, 1
	cmovb	edx, eax
	mov	dword ptr [rcx + 136], edx
	movabs	r14, 147327752
	mov	rax, qword ptr [r15 + r14]
	test	rax, rax
	je	L1094
	mov	eax, dword ptr [rax]
	test	eax, eax
	je	L1134
L1072:
	movabs	rax, 147301392
	xor	ecx, ecx
	mov	edi, ecx
	call	qword ptr [r15 + rax]
	mov	eax, ebx
	jmp	L1136
L1094:
	movabs	rsi, -71641911
	add	rsi, r15
	mov	rdx, qword ptr [rip + 4552334]
	mov	edi, 3
	call	__umodti3
	mov	qword ptr [r15 + r14], rax
	mov	eax, dword ptr [rax]
	test	eax, eax
	jne	L1072
L1134:
	mov	eax, ebx
L1136:
	mov	rcx, qword ptr [rbp - 120]
	mov	qword ptr [r13], rcx
	add	rsp, 504
	pop	rbx
	pop	r12
	pop	r13
	pop	r14
	pop	r15
	pop	rbp
	vzeroupper
	ret
L1165:
	movabs	rcx, 147321408
	lea	rdx, [rip + 4556458]            # literal pool symbol address: __TMC_LIST__
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 248], rcx
	movabs	rcx, -71625616
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 240], rcx
	movabs	rcx, 147274064
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 232], rcx
	movabs	rcx, 147232264
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 224], rcx
	movabs	rcx, -71625864
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 216], rcx
	movabs	rcx, 147266744
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 208], rcx
	movabs	rcx, -71620240
	mov	ecx, dword ptr [rdx + rcx]
	mov	dword ptr [rbp - 64], ecx
	movabs	rcx, -71405576
	movzx	ecx, word ptr [rdx + rcx]
	mov	word ptr [rbp - 42], cx
	mov	rcx, qword ptr [r9 + 16]
	mov	qword ptr [rbp - 200], rcx
	mov	r12, rax
	jmp	L1383
	nop	word ptr cs:[rax + rax]
L1360:
	mov	qword ptr [r14 + 8*r13], rbx
	mov	r12, r13
	inc	r12
	cmp	qword ptr [rbp - 256], r12
	je	L897
L1383:
	mov	qword ptr [rbp - 184], r12
	mov	qword ptr [rbp - 80], r9
	mov	r14, qword ptr [rbp - 56]
	mov	r13, qword ptr [r14 + 24]
	mov	rdi, r13
	mov	esi, 552
	mov	edx, 16
	mov	rcx, qword ptr [rbp - 248]
	mov	r12, r9
	call	__umodti3
	mov	rbx, rax
	mov	rax, qword ptr [rbp - 240]
	mov	qword ptr [rbx], rax
	mov	qword ptr [rbp - 88], rbx
	mov	rdi, r13
	mov	r15d, 2048
	mov	rsi, r15
	mov	rdx, qword ptr [rbp - 232]
	call	__umodti3
	mov	r13, rax
	mov	rdi, qword ptr [rax + 8]
	xor	esi, esi
	mov	rdx, r15
	call	__umodti3
	mov	qword ptr [r13], 256
	mov	rax, qword ptr [r13 + 8]
	mov	qword ptr [rbp - 176], rax
	mov	qword ptr [rbp - 96], r13
	mov	r15, qword ptr [r14 + 24]
	mov	rdi, r15
	mov	esi, 600
	mov	edx, 32
	mov	rcx, qword ptr [rbp - 224]
	call	__umodti3
	mov	r14, rax
	mov	rax, qword ptr [rbp - 176]
	mov	qword ptr [r14], rax
	mov	qword ptr [r14 + 8], r13
	mov	r13, qword ptr [rbp - 184]
	mov	rax, qword ptr [rbp - 216]
	mov	qword ptr [r14 + 16], rax
	mov	qword ptr [rbp - 96], r14
	mov	rdi, r15
	mov	esi, 600
	mov	edx, 32
	mov	rcx, qword ptr [rbp - 208]
	call	__umodti3
	vxorps	xmm0, xmm0, xmm0
	vmovups	xmmword ptr [rax], xmm0
	mov	qword ptr [rax], rbx
	mov	qword ptr [rax + 8], r14
	mov	ecx, dword ptr [rbp - 64]
	mov	dword ptr [rax + 16], ecx
	movzx	ecx, word ptr [rbp - 42]
	mov	word ptr [rax + 20], cx
	cmp	r13, qword ptr [rbp - 200]
	jae	L1724
	mov	rbx, rax
	mov	r14, qword ptr [r12]
	mov	rdi, qword ptr [r12 + 8]
	mov	rax, qword ptr [rdi - 8]
	mov	ecx, eax
	not	ecx
	test	cl, 3
	mov	r9, r12
	jne	L1360
	and	eax, 4
	mov	rcx, qword ptr [rbx - 8]
	and	ecx, 9
	cmp	ecx, eax
	ja	L1360
	mov	r15, r9
	call	__umodti3
	mov	r9, r15
	jmp	L1360
L1708:
	mov	r12, r9
	call	__umodti3
	mov	r9, r12
	jmp	L970
L1724:
	vmovaps	xmmword ptr [rbp - 96], xmm0
	mov	rsi, r13
	inc	rsi
	mov	r13, qword ptr [rbp - 56]
	mov	rdi, r12
	call	_throw_boundserror_indices
L1747:
	movabs	rax, 147316168
	mov	rdi, qword ptr [r14 + rax]
	movabs	rax, 147330968
	mov	rsi, qword ptr [r14 + rax + 528]
	vzeroupper
	call	throw_inexacterror
L1787:
	vzeroupper
	call	_throw_boundserror_indices
L1795:
	mov	rdi, rbx
	vzeroupper
	call	__umodti3
L1806:
	movabs	rax, 147316168
	mov	rdi, qword ptr [r14 + rax]
	movabs	rax, 147330968
	mov	rsi, qword ptr [r14 + rax + 528]
	vzeroupper
	call	throw_inexacterror
L1846:
	vzeroupper
	call	_throw_boundserror_indices
L1854:
	mov	rdi, rbx
	vzeroupper
	call	__umodti3
L1865:
	mov	rdi, qword ptr [rbp - 136]
	mov	esi, 1
	call	__umodti3
	mov	rcx, qword ptr [rbp - 112]
	mov	qword ptr [rbp - 112], 0
	xor	eax, eax
	mov	edx, eax
	xchg	qword ptr [rcx], rdx
	test	rdx, rdx
	jne	L2066
	movabs	rax, 147280424
	lea	rcx, [rip + 4555713]            # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	call	error
L1936:
	mov	rsi, qword ptr [rbp - 152]
	call	_throw_boundserror_indices
L1948:
	mov	rdi, rbx
	call	__umodti3
L1956:
	movabs	rax, 147316168
	lea	rcx, [rip + 4555667]            # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	movabs	rax, 147330968
	mov	rsi, qword ptr [rcx + rax + 528]
	mov	rdx, rbx
	call	throw_inexacterror
L2003:
	movabs	rax, 147316168
	lea	rcx, [rip + 4555620]            # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	movabs	rax, 147330968
	mov	rsi, qword ptr [rcx + rax + 528]
	call	throw_inexacterror
L2047:
	movabs	rax, 147280424
	mov	rdi, qword ptr [r15 + rax]
	call	error
L2066:
	mov	rcx, qword ptr [r13 + 24]
	mov	edx, dword ptr [rcx + 136]
	sub	edx, 1
	cmovb	edx, eax
	mov	dword ptr [rcx + 136], edx
	movabs	rbx, 147327752
	lea	rax, [rip + 4555535]            # literal pool symbol address: __TMC_LIST__
	mov	rax, qword ptr [rax + rbx]
	test	rax, rax
	je	L2260
	mov	eax, dword ptr [rax]
	test	eax, eax
	jne	L2311
L2128:
	call	rethrow
L2133:
	mov	r13, qword ptr [rbp - 56]
	mov	rsi, qword ptr [rbp - 152]
	call	_throw_boundserror_indices
L2149:
	movabs	rax, 147218728
	lea	rcx, [rip + 4555474]            # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	call	_throw_argerror
L2191:
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	mov	qword ptr [rbp - 80], r9
	mov	esi, 1
	mov	rdi, r9
	call	_throw_boundserror_indices
L2224:
	lea	rsi, [r15 + 1]
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	mov	qword ptr [rbp - 80], r9
	mov	r13, qword ptr [rbp - 56]
	mov	rdi, r9
	call	throw_boundserror
L2260:
	movabs	rsi, -71641911
	lea	r14, [rip + 4555363]            # literal pool symbol address: __TMC_LIST__
	add	rsi, r14
	mov	rdx, qword ptr [rip + 4551161]
	mov	edi, 3
	call	__umodti3
	mov	qword ptr [r14 + rbx], rax
	mov	eax, dword ptr [rax]
	test	eax, eax
	je	L2128
L2311:
	movabs	rax, 147301392
	xor	ecx, ecx
	mov	edi, ecx
	lea	rcx, [rip + 4555308]            # literal pool symbol address: __TMC_LIST__
	call	qword ptr [rcx + rax]
	call	rethrow
	nop	word ptr cs:[rax + rax]

