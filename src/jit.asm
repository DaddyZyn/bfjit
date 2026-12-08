; Optimizing Brainfuck -> x86-64 machine code JIT compiler.
;
; Emitted code contract:
;   void jit_fn(uint8_t *tape [rdi], void *putc [rsi], void *getc [rdx])
;   rbx = tape ptr, r12 = io_putc, r13 = io_getc

default rel

global jit_compile

MAX_LOOP_DEPTH  equ 4096
MAX_LIN_TERMS   equ 16

ERR_UNMATCHED_L equ -1
ERR_UNMATCHED_R equ -2
ERR_DEPTH       equ -3
ERR_OVERFLOW    equ -4

section .bss
loop_stack      resq MAX_LOOP_DEPTH
lin_offs        resd MAX_LIN_TERMS
lin_mults       resd MAX_LIN_TERMS
defer_off       resd 1
cell_zero       resb 1

section .text

; int64_t jit_compile(
;     const uint8_t *src [rdi],
;     size_t src_len     [rsi],
;     uint8_t *out_buf   [rdx],
;     size_t out_cap     [rcx]
; ) -> emitted byte count, or negative ERR_* code
jit_compile:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15

    cmp     rcx, 128
    jb      .err_overflow

    mov     r12, rdi                    ; src cursor
    lea     r13, [rdi + rsi]            ; src end
    mov     rbp, rdx                    ; out base
    mov     r14, rdx                    ; out cursor
    lea     r15, [rdx + rcx - 96]       ; out soft limit
    xor     ebx, ebx                    ; loop stack depth
    mov     dword [defer_off], 0
    mov     byte [cell_zero], 1         ; tape starts zeroed

    ; prologue: push rbx; push r12; push r13; mov rbx, rdi; mov r12, rsi; mov r13, rdx
    ; 3 pushes + ret addr = 32 bytes, keeps rsp 16-byte aligned for calls to r12/r13
    mov     byte [r14],      0x53
    mov     word [r14 + 1],  0x5441
    mov     word [r14 + 3],  0x5541
    mov     byte [r14 + 5],  0x48
    mov     word [r14 + 6],  0xFB89
    mov     byte [r14 + 8],  0x49
    mov     word [r14 + 9],  0xF489
    mov     byte [r14 + 11], 0x49
    mov     word [r14 + 12], 0xD589
    add     r14, 14

.next_tok:
    cmp     r12, r13
    jae     .finish
    cmp     r14, r15
    jae     .err_overflow

    movzx   eax, byte [r12]
    cmp     al, '+'
    je      .fold_addsub
    cmp     al, '-'
    je      .fold_addsub
    cmp     al, '>'
    je      .fold_move
    cmp     al, '<'
    je      .fold_move
    cmp     al, '.'
    je      .emit_dot
    cmp     al, ','
    je      .emit_comma
    cmp     al, '['
    je      .emit_lbracket
    cmp     al, ']'
    je      .emit_rbracket

    inc     r12
    jmp     .next_tok

; Accumulate '+'/'-' runs and emit directly at [rbx + defer_off]
.fold_addsub:
    call    scan_addsub
    and     eax, 0xFF
    jz      .next_tok

    mov     byte [cell_zero], 0
    mov     edx, [defer_off]
    cmp     al, 1
    je      .emit_inc_cell
    cmp     al, 0xFF
    je      .emit_dec_cell

    ; add byte [rbx + off], imm8
    mov     cl, 0x03
    mov     sil, 0x80
    call    emit_op_rbx_off
    mov     [r14], al
    inc     r14
    jmp     .next_tok

.emit_inc_cell:
    mov     cl, 0x03                    ; inc byte [rbx + off]
    mov     sil, 0xFE
    call    emit_op_rbx_off
    jmp     .next_tok

.emit_dec_cell:
    mov     cl, 0x0B                    ; dec byte [rbx + off]
    mov     sil, 0xFE
    call    emit_op_rbx_off
    jmp     .next_tok

; Defer '>'/'<' into compile-time pointer offset; flushed at loop boundaries
.fold_move:
    xor     edx, edx
.move_loop:
    cmp     r12, r13
    jae     .move_done
    movzx   eax, byte [r12]
    cmp     al, '>'
    je      .do_right
    cmp     al, '<'
    je      .do_left
    cmp     al, '+'
    je      .move_done
    cmp     al, '-'
    je      .move_done
    cmp     al, '.'
    je      .move_done
    cmp     al, ','
    je      .move_done
    cmp     al, '['
    je      .move_done
    cmp     al, ']'
    je      .move_done
    inc     r12
    jmp     .move_loop
.do_right:
    inc     edx
    inc     r12
    jmp     .move_loop
.do_left:
    dec     edx
    inc     r12
    jmp     .move_loop
.move_done:
    test    edx, edx
    jz      .next_tok
    add     [defer_off], edx
    mov     byte [cell_zero], 0
    jmp     .next_tok

.emit_dot:
    inc     r12
    ; movzx edi, byte [rbx + off]
    mov     word [r14], 0xB60F
    add     r14, 2
    mov     edx, [defer_off]
    mov     cl, 0x3B
    call    emit_modrm_rbx_off
    ; call r12
    mov     word [r14],     0xFF41
    mov     byte [r14 + 2], 0xD4
    add     r14, 3
    jmp     .next_tok

.emit_comma:
    inc     r12
    mov     byte [cell_zero], 0
    ; call r13
    mov     word [r14],     0xFF41
    mov     byte [r14 + 2], 0xD5
    add     r14, 3
    ; mov byte [rbx + off], al
    mov     edx, [defer_off]
    mov     cl, 0x03
    mov     sil, 0x88
    call    emit_op_rbx_off
    jmp     .next_tok

.emit_lbracket:
    inc     r12

    ; Dead-loop elimination: cell is statically known 0 (start of tape, after ']', etc.)
    cmp     byte [cell_zero], 0
    jne     .skip_dead_loop

    ; Try clear/clear+add, SSE2/strided scan, or linear transfer loop (keeps defer_off)
    call    try_special_loop
    cmp     rax, 1
    je      .next_tok
    cmp     rax, ERR_OVERFLOW
    je      .err_overflow

    call    flush_ptr_off

    ; General loop header: cmp byte [rbx], 0; jz rel32 (patched at ']')
    cmp     ebx, MAX_LOOP_DEPTH
    jae     .err_depth

    mov     word [r14],      0x3B80     ; cmp byte [rbx], 0
    mov     byte [r14 + 2],  0x00
    mov     word [r14 + 3],  0x840F     ; jz rel32
    mov     dword [r14 + 5], 0
    lea     rax, [r14 + 5]              ; patch site
    lea     rcx, [loop_stack]
    mov     [rcx + rbx * 8], rax
    inc     ebx
    add     r14, 9
    mov     byte [cell_zero], 0
    jmp     .next_tok

.skip_dead_loop:
    mov     ecx, 1
.dead_scan:
    cmp     r12, r13
    jae     .err_unmatched_l
    movzx   eax, byte [r12]
    inc     r12
    cmp     al, '['
    je      .dead_inc
    cmp     al, ']'
    jne     .dead_scan
    dec     ecx
    jnz     .dead_scan
    jmp     .next_tok
.dead_inc:
    inc     ecx
    jmp     .dead_scan

.emit_rbracket:
    inc     r12
    test    ebx, ebx
    jz      .err_unmatched_r
    dec     ebx

    call    flush_ptr_off

    lea     rcx, [loop_stack]
    mov     rax, [rcx + rbx * 8]        ; patch site of matching jz rel32
    lea     rdx, [rax + 4]              ; first byte of loop body

    ; Bottom-tested loop: cmp byte [rbx], 0; jnz body_start
    mov     word [r14],     0x3B80
    mov     byte [r14 + 2], 0x00

    ; Use 2-byte jnz rel8 if body fits within -128 bytes
    lea     rcx, [r14 + 5]
    mov     r8, rdx
    sub     r8, rcx
    cmp     r8, -128
    jl      .rbracket_rel32
    mov     byte [r14 + 3], 0x75        ; jnz rel8
    mov     [r14 + 4], r8b
    add     r14, 5
    jmp     .patch_jz

.rbracket_rel32:
    mov     word [r14 + 3], 0x850F      ; jnz rel32
    lea     rcx, [r14 + 9]
    sub     rdx, rcx
    mov     [r14 + 5], edx
    add     r14, 9

.patch_jz:
    mov     rcx, r14
    sub     rcx, rax
    sub     rcx, 4
    mov     [rax], ecx
    mov     byte [cell_zero], 1
    jmp     .next_tok

.finish:
    test    ebx, ebx
    jnz     .err_unmatched_l

    ; epilogue: pop r13; pop r12; pop rbx; ret
    mov     word [r14],     0x5D41
    mov     word [r14 + 2], 0x5C41
    mov     byte [r14 + 4], 0x5B
    mov     byte [r14 + 5], 0xC3
    add     r14, 6

    mov     rax, r14
    sub     rax, rbp
    jmp     .ret

.err_unmatched_l:
    mov     rax, ERR_UNMATCHED_L
    jmp     .ret
.err_unmatched_r:
    mov     rax, ERR_UNMATCHED_R
    jmp     .ret
.err_depth:
    mov     rax, ERR_DEPTH
    jmp     .ret
.err_overflow:
    mov     rax, ERR_OVERFLOW
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; Consume consecutive '+'/'-' (skipping non-BF comments), returning net delta in eax.
scan_addsub:
    xor     eax, eax
.loop:
    cmp     r12, r13
    jae     .done
    movzx   ecx, byte [r12]
    cmp     cl, '+'
    je      .inc
    cmp     cl, '-'
    je      .dec
    cmp     cl, '>'
    je      .done
    cmp     cl, '<'
    je      .done
    cmp     cl, '.'
    je      .done
    cmp     cl, ','
    je      .done
    cmp     cl, '['
    je      .done
    cmp     cl, ']'
    je      .done
    inc     r12
    jmp     .loop
.inc:
    inc     eax
    inc     r12
    jmp     .loop
.dec:
    dec     eax
    inc     r12
    jmp     .loop
.done:
    ret

; Materialize defer_off into rbx and reset defer_off to 0.
flush_ptr_off:
    mov     ecx, [defer_off]
    test    ecx, ecx
    jz      .done
    mov     dword [defer_off], 0
    cmp     ecx, 1
    je      .inc_ptr
    cmp     ecx, -1
    je      .dec_ptr
    cmp     ecx, 127
    jg      .add32
    cmp     ecx, -128
    jl      .add32
    mov     byte [r14],     0x48        ; add rbx, imm8
    mov     word [r14 + 1], 0xC383
    mov     [r14 + 3], cl
    add     r14, 4
    ret
.inc_ptr:
    mov     byte [r14],     0x48        ; inc rbx
    mov     word [r14 + 1], 0xC3FF
    add     r14, 3
    ret
.dec_ptr:
    mov     byte [r14],     0x48        ; dec rbx
    mov     word [r14 + 1], 0xCBFF
    add     r14, 3
    ret
.add32:
    mov     byte [r14],     0x48        ; add rbx, imm32
    mov     word [r14 + 1], 0xC381
    mov     [r14 + 3], ecx
    add     r14, 7
.done:
    ret

; Emit 1-byte opcode (sil) + ModRM/disp for [rbx + edx] (base ModRM with mod=00 in cl).
emit_op_rbx_off:
    mov     [r14], sil
    inc     r14
emit_modrm_rbx_off:
    test    edx, edx
    jz      .disp0
    cmp     edx, 127
    jg      .disp32
    cmp     edx, -128
    jl      .disp32
    or      cl, 0x40
    mov     [r14], cl
    mov     [r14 + 1], dl
    add     r14, 2
    ret
.disp0:
    mov     [r14], cl
    inc     r14
    ret
.disp32:
    or      cl, 0x80
    mov     [r14], cl
    mov     [r14 + 1], edx
    add     r14, 5
    ret

; Peek from r12 (just past '[') for:
;   1. Clear / clear+add: [-]+++++ -> mov byte [rbx + off], imm8
;   2. SSE2 scan loops [>] / [<] and tight rel8 strided scans [>>] / [<<]
;   3. Linear transfer/mul loops: [->+<], [+>-<], [->+++>+<<] (keeps defer_off!)
; Returns rax = 1 if fused (advancing r12 past ']'), 0 if not a match, ERR_OVERFLOW on full buf.
try_special_loop:
    mov     rsi, r12                    ; scan cursor
    xor     ecx, ecx                    ; cur_off
    xor     edx, edx                    ; cell0_delta
    xor     r8d, r8d                    ; term count (0..MAX_LIN_TERMS)
    lea     r9, [lin_offs]
    lea     r10, [lin_mults]

.scan:
    cmp     rsi, r13
    jae     .no_match
    movzx   eax, byte [rsi]
    inc     rsi

    cmp     al, ']'
    je      .check_valid
    cmp     al, '['
    je      .no_match
    cmp     al, '.'
    je      .no_match
    cmp     al, ','
    je      .no_match
    cmp     al, '>'
    je      .off_inc
    cmp     al, '<'
    je      .off_dec
    cmp     al, '+'
    je      .val_inc
    cmp     al, '-'
    je      .val_dec
    jmp     .scan

.off_inc:
    inc     ecx
    jmp     .scan
.off_dec:
    dec     ecx
    jmp     .scan

.val_inc:
    test    ecx, ecx
    jnz     .term_inc
    inc     edx
    jmp     .scan
.val_dec:
    test    ecx, ecx
    jnz     .term_dec
    dec     edx
    jmp     .scan

.term_inc:
    mov     r11d, 1
    jmp     .add_term
.term_dec:
    mov     r11d, -1

.add_term:
    xor     eax, eax
.find_term:
    cmp     eax, r8d
    jae     .new_term
    cmp     [r9 + rax * 4], ecx
    je      .update_term
    inc     eax
    jmp     .find_term
.update_term:
    add     [r10 + rax * 4], r11d
    jmp     .scan
.new_term:
    cmp     r8d, MAX_LIN_TERMS
    jae     .no_match
    mov     [r9 + r8 * 4], ecx
    mov     [r10 + r8 * 4], r11d
    inc     r8d
    jmp     .scan

.check_valid:
    ; Scan loops: no cell writes, non-zero stride
    test    r8d, r8d
    jnz     .check_net_zero
    test    edx, edx
    jnz     .check_net_zero
    cmp     ecx, 1
    je      .emit_scan_fwd
    cmp     ecx, -1
    je      .emit_scan_bwd
    test    ecx, ecx
    jz      .no_match
    cmp     ecx, 127
    jg      .no_match
    cmp     ecx, -128
    jl      .no_match
    jmp     .emit_scan_stride

; SSE2 16-byte forward scan:
;   pxor xmm0, xmm0
;   .l: movdqu xmm1, [rbx]; pcmpeqb xmm1, xmm0; pmovmskb eax, xmm1
;       test eax, eax; jnz .f; add rbx, 16; jmp .l
;   .f: bsf eax, eax; add rbx, rax
.emit_scan_fwd:
    call    flush_ptr_off
    mov     dword [r14],      0xC0EF0F66
    mov     dword [r14 + 4],  0x0B6F0FF3
    mov     dword [r14 + 8],  0xC8740F66
    mov     dword [r14 + 12], 0xC1D70F66
    mov     dword [r14 + 16], 0x0675C085
    mov     dword [r14 + 20], 0x10C38348
    mov     word  [r14 + 24], 0xEAEB
    mov     dword [r14 + 26], 0x48C0BC0F
    mov     word  [r14 + 30], 0xC301
    add     r14, 32
    mov     r12, rsi
    mov     byte [cell_zero], 1
    mov     eax, 1
    ret

; SSE2 16-byte backward scan (avoids std/cld microcode penalty):
;   pxor xmm0, xmm0; sub rbx, 15
;   .l: movdqu xmm1, [rbx]; pcmpeqb xmm1, xmm0; pmovmskb eax, xmm1
;       test eax, eax; jnz .f; sub rbx, 16; jmp .l
;   .f: bsr eax, eax; add rbx, rax
.emit_scan_bwd:
    call    flush_ptr_off
    mov     dword [r14],      0xC0EF0F66
    mov     dword [r14 + 4],  0x0FEB8348
    mov     dword [r14 + 8],  0x0B6F0FF3
    mov     dword [r14 + 12], 0xC8740F66
    mov     dword [r14 + 16], 0xC1D70F66
    mov     dword [r14 + 20], 0x0675C085
    mov     dword [r14 + 24], 0x10EB8348
    mov     word  [r14 + 28], 0xEAEB
    mov     dword [r14 + 30], 0x48C0BD0F
    mov     word  [r14 + 34], 0xC301
    add     r14, 36
    mov     r12, rsi
    mov     byte [cell_zero], 1
    mov     eax, 1
    ret

; Tight rel8 strided scan ([>>], [<<], [>>>>], etc.):
;   cmp byte [rbx], 0; jz +9; .l: add rbx, stride8; cmp byte [rbx], 0; jnz -9
.emit_scan_stride:
    mov     r11d, ecx                   ; save stride
    call    flush_ptr_off
    mov     word  [r14],      0x3B80
    mov     byte  [r14 + 2],  0x00
    mov     word  [r14 + 3],  0x0974
    mov     byte  [r14 + 5],  0x48
    mov     word  [r14 + 6],  0xC383
    mov     [r14 + 8],        r11b
    mov     word  [r14 + 9],  0x3B80
    mov     byte  [r14 + 11], 0x00
    mov     word  [r14 + 12], 0xF775
    add     r14, 14
    mov     r12, rsi
    mov     byte [cell_zero], 1
    mov     eax, 1
    ret

.check_net_zero:
    test    ecx, ecx                    ; net pointer movement must be 0
    jnz     .no_match
    and     edx, 0xFF

    ; Clear idiom: [-], [+], [---], etc. Fold any trailing +/- into mov byte [rbx + off], imm8
    test    r8d, r8d
    jnz     .check_linear
    test    dl, 1                       ; odd delta always hits 0 mod 256
    jz      .no_match

    mov     r12, rsi
    call    scan_addsub                 ; eax = trailing +/- delta (0 if none)
    and     eax, 0xFF
    setz    byte [cell_zero]
    mov     edx, [defer_off]
    mov     cl, 0x03                    ; mov byte [rbx + off], imm8
    mov     sil, 0xC6
    call    emit_op_rbx_off
    mov     [r14], al
    inc     r14
    mov     eax, 1
    ret

.check_linear:
    cmp     dl, 0xFF                    ; -1 counter
    je      .linear_ok
    cmp     dl, 0x01                    ; +1 counter (runs -cell0 mod 256 times)
    jne     .no_match

.linear_ok:
    mov     r11d, edx                   ; save counter delta (0xFF or 0x01)
    mov     rdi, rsi                    ; save post-']' src ptr across emit helpers

    ; worst case: 24 bytes header + 10 bytes per term
    mov     eax, r8d
    imul    eax, 10
    lea     rax, [r14 + rax + 24]
    cmp     rax, r15
    jae     .overflow

    ; movzx eax, byte [rbx + defer_off]
    mov     word [r14], 0xB60F
    add     r14, 2
    mov     edx, [defer_off]
    mov     cl, 0x03
    call    emit_modrm_rbx_off

    ; Skip RMW stores when counter cell is already 0: test al, al; jz rel32
    mov     word  [r14],     0xC084
    mov     word  [r14 + 2], 0x840F
    mov     dword [r14 + 4], 0
    lea     rsi, [r14 + 4]              ; jz patch site (rsi free now, saved in rdi)
    add     r14, 8

    cmp     r11b, 1
    jne     .no_neg
    mov     word [r14], 0xD8F7          ; neg eax
    add     r14, 2
.no_neg:
    ; mov byte [rbx + defer_off], 0
    mov     edx, [defer_off]
    mov     cl, 0x03
    push    rsi
    mov     sil, 0xC6
    call    emit_op_rbx_off
    pop     rsi
    mov     byte [r14], 0
    inc     r14

    xor     r11d, r11d
.emit_terms:
    cmp     r11d, r8d
    jae     .fused_done

    mov     edx, [r9 + r11 * 4]         ; relative term offset
    add     edx, [defer_off]            ; fold defer_off directly into [rbx + disp]
    mov     eax, [r10 + r11 * 4]        ; mult
    and     eax, 0xFF
    jz      .next_term

    push    rsi
    cmp     al, 1
    je      .emit_add_al
    cmp     al, 0xFF
    je      .emit_sub_al

    ; imul edx_tmp, eax, imm8 -> use r11? no, emitted code uses edx!
    mov     word [r14], 0xD06B          ; imul edx, eax, imm8
    mov     [r14 + 2], al
    add     r14, 3
    ; add byte [rbx + off], dl
    mov     cl, 0x13
    mov     sil, 0x00
    call    emit_op_rbx_off
    pop     rsi
    jmp     .next_term

.emit_add_al:
    mov     cl, 0x03                    ; add byte [rbx + off], al
    mov     sil, 0x00
    call    emit_op_rbx_off
    pop     rsi
    jmp     .next_term

.emit_sub_al:
    mov     cl, 0x03                    ; sub byte [rbx + off], al
    mov     sil, 0x28
    call    emit_op_rbx_off
    pop     rsi

.next_term:
    inc     r11d
    jmp     .emit_terms

.fused_done:
    ; Patch zero-skip jz rel32 to jump here
    mov     rcx, r14
    sub     rcx, rsi
    sub     rcx, 4
    mov     [rsi], ecx

    mov     r12, rdi
    mov     byte [cell_zero], 1
    mov     eax, 1
    ret

.no_match:
    xor     eax, eax
    ret

.overflow:
    mov     rax, ERR_OVERFLOW
    ret
