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
	lea	r14, [rip + 46495783]           # literal pool symbol address: __TMC_LIST__
	mov	ebx, edi
	mov	qword ptr [rbp - 128], 24
	mov	rax, qword ptr [r13]
	mov	qword ptr [rbp - 120], rax
	lea	rax, [rbp - 128]
	mov	qword ptr [r13], rax
	mov	rax, qword ptr [r13 + 24]
	mov	rax, qword ptr [rax + 16]
	mov	rax, qword ptr [rax]
	movabs	r15, 147321872
	mov	rax, qword ptr [r14 + r15]
	test	rax, rax
	jne	L134
	movabs	rsi, -71641163
	add	rsi, r14
	mov	rdx, qword ptr [rip + 46491563]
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
	jne	L1732
	mov	ecx, eax
	lea	rsi, [r12 + 1]
	cmp	eax, 2
	mov	eax, 1
	cmovae	eax, ecx
	movabs	rcx, 147322928
	mov	rdi, qword ptr [r14 + rcx]
	cmp	qword ptr [rdi + 16], r12
	jbe	L1772
	mov	rcx, qword ptr [rdi]
	mov	rcx, qword ptr [rcx + 8*r12]
	mov	rdx, qword ptr [rip + 46491443]
	mov	rbx, qword ptr [rdx]
	test	rcx, rcx
	je	L1780
	mov	rdx, qword ptr [rcx + 16]
	mov	rcx, rdx
	shr	rcx, 32
	jne	L1791
	add	eax, eax
	cmp	eax, edx
	mov	eax, edx
	jbe	L1136
	mov	qword ptr [rbp - 144], rdi
	movabs	rax, 147287336
	mov	rdi, qword ptr [r14 + rax]
	cmp	qword ptr [rdi + 16], r12
	jbe	L1831
	mov	qword ptr [rbp - 152], rsi
	mov	rax, qword ptr [rdi]
	mov	r14, qword ptr [rax + 8*r12]
	test	r14, r14
	je	L1839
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
	jne	L1850
	mov	qword ptr [r13 + 40], r14
	mov	rdi, qword ptr [rbp - 144]
	cmp	qword ptr [rdi + 16], r12
	movabs	r15, 147321872
	jbe	L1921
	mov	rax, qword ptr [rdi]
	mov	qword ptr [rbp - 160], r12
	mov	r12, qword ptr [rax + 8*r12]
	test	r12, r12
	je	L1933
	mov	rbx, qword ptr [r12 + 16]
	mov	rax, rbx
	shr	rax, 32
	jne	L1941
	lea	rax, [rip + 46495361]           # literal pool symbol address: __TMC_LIST__
	mov	rax, qword ptr [rax + r15]
	test	rax, rax
	jne	L517
	mov	qword ptr [rbp - 72], r12
	movabs	rsi, -71641163
	lea	r14, [rip + 46495331]           # literal pool symbol address: __TMC_LIST__
	add	rsi, r14
	mov	rdx, qword ptr [rip + 46491177]
	mov	edi, 2
	call	__umodti3
	mov	qword ptr [r14 + r15], rax
L517:
	mov	rax, qword ptr [rax]
	mov	rcx, qword ptr [rbp - 160]
	mov	eax, dword ptr [rax + 4*rcx]
	movsxd	rdx, eax
	cmp	rdx, rax
	jne	L1988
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
	movabs	rax, 147242168
	lea	r15, [rip + 46495207]           # literal pool symbol address: __TMC_LIST__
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
	lea	r15, [rip + 46495145]           # literal pool symbol address: __TMC_LIST__
	jmp	L977
L684:
	movabs	rax, 147262152
	lea	r15, [rip + 46495123]           # literal pool symbol address: __TMC_LIST__
	mov	rbx, qword ptr [r15 + rax]
L705:
	mov	r14, qword ptr [rbx + 8]
	movabs	rax, 147274704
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
	jle	L2134
	cmp	dword ptr [rbp - 60], 0
	je	L2176
	cmp	r8, r15
	ja	L2209
	mov	rcx, qword ptr [r12]
	mov	rdx, qword ptr [r12 + 8]
	movabs	rax, 147325024
	lea	rsi, [rip + 46494992]           # literal pool symbol address: __TMC_LIST__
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
	jbe	L2118
	mov	rbx, qword ptr [rdi]
	mov	rdi, qword ptr [rdi + 8]
	mov	rax, qword ptr [rdi - 8]
	mov	ecx, eax
	not	ecx
	test	cl, 3
	mov	r13, qword ptr [rbp - 56]
	lea	r15, [rip + 46494874]           # literal pool symbol address: __TMC_LIST__
	jne	L970
	and	eax, 4
	mov	rcx, qword ptr [r9 - 8]
	and	ecx, 9
	cmp	ecx, eax
	jbe	L1693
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
	je	L2032
	mov	rcx, qword ptr [r13 + 24]
	mov	edx, dword ptr [rcx + 136]
	sub	edx, 1
	cmovb	edx, eax
	mov	dword ptr [rcx + 136], edx
	movabs	r14, 147268304
	mov	rax, qword ptr [r15 + r14]
	test	rax, rax
	je	L1094
	mov	eax, dword ptr [rax]
	test	eax, eax
	je	L1134
L1072:
	movabs	rax, 147324016
	xor	ecx, ecx
	mov	edi, ecx
	call	qword ptr [r15 + rax]
	mov	eax, ebx
	jmp	L1136
L1094:
	movabs	rsi, -71645072
	add	rsi, r15
	mov	rdx, qword ptr [rip + 46490510]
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
	movabs	rcx, 147232808
	lea	rdx, [rip + 46494642]           # literal pool symbol address: __TMC_LIST__
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 248], rcx
	movabs	rcx, -71632352
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 240], rcx
	movabs	rcx, 147246496
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 232], rcx
	movabs	rcx, 147260088
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 224], rcx
	movabs	rcx, -71632600
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 216], rcx
	movabs	rcx, 147285152
	mov	rcx, qword ptr [rdx + rcx]
	mov	qword ptr [rbp - 208], rcx
	movabs	rcx, -71472800
	movzx	ecx, word ptr [rdx + rcx]
	mov	word ptr [rbp - 42], cx
	mov	rcx, qword ptr [r9 + 16]
	mov	qword ptr [rbp - 200], rcx
	mov	r12, rax
	jmp	L1367
	nop	word ptr cs:[rax + rax]
L1344:
	mov	qword ptr [r14 + 8*r13], rbx
	mov	r12, r13
	inc	r12
	cmp	qword ptr [rbp - 256], r12
	je	L897
L1367:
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
	mov	dword ptr [rax + 16], 0
	movzx	ecx, word ptr [rbp - 42]
	mov	word ptr [rax + 20], cx
	cmp	r13, qword ptr [rbp - 200]
	jae	L1709
	mov	rbx, rax
	mov	r14, qword ptr [r12]
	mov	rdi, qword ptr [r12 + 8]
	mov	rax, qword ptr [rdi - 8]
	mov	ecx, eax
	not	ecx
	test	cl, 3
	mov	r9, r12
	jne	L1344
	and	eax, 4
	mov	rcx, qword ptr [rbx - 8]
	and	ecx, 9
	cmp	ecx, eax
	ja	L1344
	mov	r15, r9
	call	__umodti3
	mov	r9, r15
	jmp	L1344
L1693:
	mov	r12, r9
	call	__umodti3
	mov	r9, r12
	jmp	L970
L1709:
	vmovaps	xmmword ptr [rbp - 96], xmm0
	mov	rsi, r13
	inc	rsi
	mov	r13, qword ptr [rbp - 56]
	mov	rdi, r12
	call	_throw_boundserror_indices
L1732:
	movabs	rax, 147310272
	mov	rdi, qword ptr [r14 + rax]
	movabs	rax, 147332464
	mov	rsi, qword ptr [r14 + rax + 528]
	vzeroupper
	call	throw_inexacterror
L1772:
	vzeroupper
	call	_throw_boundserror_indices
L1780:
	mov	rdi, rbx
	vzeroupper
	call	__umodti3
L1791:
	movabs	rax, 147310272
	mov	rdi, qword ptr [r14 + rax]
	movabs	rax, 147332464
	mov	rsi, qword ptr [r14 + rax + 528]
	vzeroupper
	call	throw_inexacterror
L1831:
	vzeroupper
	call	_throw_boundserror_indices
L1839:
	mov	rdi, rbx
	vzeroupper
	call	__umodti3
L1850:
	mov	rdi, qword ptr [rbp - 136]
	mov	esi, 1
	call	__umodti3
	mov	rcx, qword ptr [rbp - 112]
	mov	qword ptr [rbp - 112], 0
	xor	eax, eax
	mov	edx, eax
	xchg	qword ptr [rcx], rdx
	test	rdx, rdx
	jne	L2051
	movabs	rax, 147241136
	lea	rcx, [rip + 46493912]           # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	call	error
L1921:
	mov	rsi, qword ptr [rbp - 152]
	call	_throw_boundserror_indices
L1933:
	mov	rdi, rbx
	call	__umodti3
L1941:
	movabs	rax, 147310272
	lea	rcx, [rip + 46493866]           # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	movabs	rax, 147332464
	mov	rsi, qword ptr [rcx + rax + 528]
	mov	rdx, rbx
	call	throw_inexacterror
L1988:
	movabs	rax, 147310272
	lea	rcx, [rip + 46493819]           # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	movabs	rax, 147332464
	mov	rsi, qword ptr [rcx + rax + 528]
	call	throw_inexacterror
L2032:
	movabs	rax, 147241136
	mov	rdi, qword ptr [r15 + rax]
	call	error
L2051:
	mov	rcx, qword ptr [r13 + 24]
	mov	edx, dword ptr [rcx + 136]
	sub	edx, 1
	cmovb	edx, eax
	mov	dword ptr [rcx + 136], edx
	movabs	rbx, 147268304
	lea	rax, [rip + 46493734]           # literal pool symbol address: __TMC_LIST__
	mov	rax, qword ptr [rax + rbx]
	test	rax, rax
	je	L2245
	mov	eax, dword ptr [rax]
	test	eax, eax
	jne	L2296
L2113:
	call	rethrow
L2118:
	mov	r13, qword ptr [rbp - 56]
	mov	rsi, qword ptr [rbp - 152]
	call	_throw_boundserror_indices
L2134:
	movabs	rax, 147227464
	lea	rcx, [rip + 46493673]           # literal pool symbol address: __TMC_LIST__
	mov	rdi, qword ptr [rcx + rax]
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	call	_throw_argerror
L2176:
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	mov	qword ptr [rbp - 80], r9
	mov	esi, 1
	mov	rdi, r9
	call	_throw_boundserror_indices
L2209:
	lea	rsi, [r15 + 1]
	mov	qword ptr [rbp - 88], 0
	mov	qword ptr [rbp - 72], 0
	mov	qword ptr [rbp - 80], r9
	mov	r13, qword ptr [rbp - 56]
	mov	rdi, r9
	call	throw_boundserror
L2245:
	movabs	rsi, -71645072
	lea	r14, [rip + 46493562]           # literal pool symbol address: __TMC_LIST__
	add	rsi, r14
	mov	rdx, qword ptr [rip + 46489352]
	mov	edi, 3
	call	__umodti3
	mov	qword ptr [r14 + rbx], rax
	mov	eax, dword ptr [rax]
	test	eax, eax
	je	L2113
L2296:
	movabs	rax, 147324016
	xor	ecx, ecx
	mov	edi, ecx
	lea	rcx, [rip + 46493507]           # literal pool symbol address: __TMC_LIST__
	call	qword ptr [rcx + rax]
	call	rethrow
	nop	word ptr cs:[rax + rax]

