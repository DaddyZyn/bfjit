; Buffered stdio helpers invoked directly by JITted code.
; Preserves rbx, rbp, r12-r15 (JIT holds tape ptr in rbx, fn ptrs in r12/r13).

default rel

extern os_write_stdout
extern os_read_stdin

global io_putc
global io_getc
global io_flush

OUT_BUF_SIZE    equ 4096

section .bss
out_buf         resb OUT_BUF_SIZE
out_pos         resq 1

section .text

; void io_putc(uint8_t ch in dil)
io_putc:
    mov     rax, [out_pos]
    lea     rcx, [out_buf]
    mov     [rcx + rax], dil
    inc     rax
    mov     [out_pos], rax

    cmp     dil, 10             ; flush on newline for interactive output
    je      io_flush
    cmp     rax, OUT_BUF_SIZE
    jae     io_flush
    ret

; void io_flush(void)
io_flush:
    mov     rsi, [out_pos]
    test    rsi, rsi
    jz      .done
    mov     qword [out_pos], 0
    sub     rsp, 8
    lea     rdi, [out_buf]
    call    os_write_stdout
    add     rsp, 8
.done:
    ret

; uint8_t io_getc(void) -> al (0 on EOF)
io_getc:
    sub     rsp, 24             ; align stack + 1-byte read slot at [rsp]
    call    io_flush
    mov     rdi, rsp
    mov     esi, 1
    call    os_read_stdin
    test    rax, rax
    jz      .eof
    movzx   eax, byte [rsp]
    add     rsp, 24
    ret
.eof:
    xor     eax, eax
    add     rsp, 24
    ret
