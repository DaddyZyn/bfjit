; bfjit entry driver (OS-agnostic)

default rel

extern os_alloc_rw
extern os_make_rx
extern os_free
extern os_read_file
extern os_write_stdout
extern os_write_stderr

extern jit_compile
extern io_putc
extern io_getc
extern io_flush

global bfjit_main

TAPE_SIZE       equ 65536
TAPE_PAD        equ 4096
JIT_BUF_SIZE    equ 4 * 1024 * 1024

section .rodata
msg_usage       db "usage: bfjit [-d] <file.bf>", 10
len_usage       equ $ - msg_usage

msg_open        db "bfjit: failed to read input file", 10
len_open        equ $ - msg_open

msg_oom         db "bfjit: out of memory", 10
len_oom         equ $ - msg_oom

msg_mprot       db "bfjit: failed to mark jit buffer executable", 10
len_mprot       equ $ - msg_mprot

msg_unmatch_l   db "bfjit: syntax error: unmatched '['", 10
len_unmatch_l   equ $ - msg_unmatch_l

msg_unmatch_r   db "bfjit: syntax error: unmatched ']'", 10
len_unmatch_r   equ $ - msg_unmatch_r

msg_depth       db "bfjit: error: loop nesting limit exceeded", 10
len_depth       equ $ - msg_depth

msg_overflow    db "bfjit: error: jit code buffer full", 10
len_overflow    equ $ - msg_overflow

section .text

; int bfjit_main(const char *path [rdi], int dump_mode [rsi])
bfjit_main:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 16             ; [rsp] = src_size, [rsp+8] = dump_mode, 16-byte aligned

    mov     [rsp + 8], rsi
    test    rdi, rdi
    jz      .err_usage

    lea     rsi, [rsp]
    call    os_read_file
    test    rax, rax
    jz      .err_open
    mov     r12, rax            ; src_buf
    mov     r13, [rsp]          ; src_size

    mov     edi, JIT_BUF_SIZE
    call    os_alloc_rw
    test    rax, rax
    jz      .err_oom
    mov     r14, rax            ; jit_buf

    mov     rdi, r12
    mov     rsi, r13
    mov     rdx, r14
    mov     ecx, JIT_BUF_SIZE
    call    jit_compile
    test    rax, rax
    js      .err_jit
    mov     rbx, rax            ; emitted code size

    ; done with source buffer
    mov     rdi, r12
    lea     rsi, [r13 + 1]
    call    os_free
    xor     r12d, r12d

    ; -d: write raw x86-64 machine code to stdout and exit
    cmp     qword [rsp + 8], 0
    je      .exec_jit
    mov     rdi, r14
    mov     rsi, rbx
    call    os_write_stdout
    mov     rdi, r14
    mov     esi, JIT_BUF_SIZE
    call    os_free
    xor     eax, eax
    jmp     .exit

.exec_jit:
    ; W^X: flip JIT pages RW -> RX before executing
    mov     rdi, r14
    mov     esi, JIT_BUF_SIZE
    call    os_make_rx
    test    rax, rax
    jnz     .err_mprot

    ; zeroed tape with 4KB negative-offset cushion
    mov     edi, TAPE_SIZE + TAPE_PAD * 2
    call    os_alloc_rw
    test    rax, rax
    jz      .err_oom
    mov     r15, rax            ; tape_base

    lea     rdi, [r15 + TAPE_PAD]
    lea     rsi, [io_putc]
    lea     rdx, [io_getc]
    call    r14

    call    io_flush

    mov     rdi, r15
    mov     esi, TAPE_SIZE + TAPE_PAD * 2
    call    os_free

    mov     rdi, r14
    mov     esi, JIT_BUF_SIZE
    call    os_free

    xor     eax, eax
    jmp     .exit

.err_usage:
    lea     rdi, [msg_usage]
    mov     esi, len_usage
    jmp     .fail_msg

.err_open:
    lea     rdi, [msg_open]
    mov     esi, len_open
    jmp     .fail_msg

.err_oom:
    lea     rdi, [msg_oom]
    mov     esi, len_oom
    jmp     .fail_msg

.err_mprot:
    lea     rdi, [msg_mprot]
    mov     esi, len_mprot
    jmp     .fail_msg

.err_jit:
    cmp     rax, -1
    je      .e_l
    cmp     rax, -2
    je      .e_r
    cmp     rax, -3
    je      .e_d
    lea     rdi, [msg_overflow]
    mov     esi, len_overflow
    jmp     .fail_msg
.e_l:
    lea     rdi, [msg_unmatch_l]
    mov     esi, len_unmatch_l
    jmp     .fail_msg
.e_r:
    lea     rdi, [msg_unmatch_r]
    mov     esi, len_unmatch_r
    jmp     .fail_msg
.e_d:
    lea     rdi, [msg_depth]
    mov     esi, len_depth

.fail_msg:
    call    os_write_stderr
    mov     eax, 1

.exit:
    add     rsp, 16
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
