; Linux x86-64 raw syscall backend (zero libc)
; Internal ABI: rdi, rsi, rdx -> rax. Callee-saved: rbx, rbp, r12-r15.

default rel

extern bfjit_main

global _start
global os_alloc_rw
global os_make_rx
global os_free
global os_read_file
global os_write_stdout
global os_write_stderr
global os_read_stdin
global os_exit

SYS_READ        equ 0
SYS_WRITE       equ 1
SYS_OPEN        equ 2
SYS_CLOSE       equ 3
SYS_FSTAT       equ 5
SYS_MMAP        equ 9
SYS_MPROTECT    equ 10
SYS_MUNMAP      equ 11
SYS_EXIT        equ 60

EINTR           equ 4
O_RDONLY        equ 0
PROT_READ       equ 1
PROT_WRITE      equ 2
PROT_EXEC       equ 4
MAP_PRIVATE     equ 0x02
MAP_ANONYMOUS   equ 0x20

section .text

_start:
    ; kernel leaves argc at [rsp], argv[0] at [rsp+8], argv[1] at [rsp+16], argv[2] at [rsp+24]
    mov     rax, [rsp]
    xor     edi, edi
    xor     esi, esi
    cmp     rax, 2
    jb      .run
    mov     rcx, [rsp + 16]
    cmp     word [rcx], 0x642D  ; "-d"
    jne     .arg1
    cmp     byte [rcx + 2], 0
    jne     .arg1
    mov     esi, 1
    cmp     rax, 3
    jb      .run                ; -d with no filename -> usage
    mov     rdi, [rsp + 24]
    jmp     .run
.arg1:
    mov     rdi, rcx
.run:
    and     rsp, -16
    call    bfjit_main

    mov     rdi, rax
    mov     eax, SYS_EXIT
    syscall

; void *os_alloc_rw(size_t size)
os_alloc_rw:
    mov     rsi, rdi
    xor     edi, edi
    mov     edx, PROT_READ | PROT_WRITE
    mov     r10d, MAP_PRIVATE | MAP_ANONYMOUS
    mov     r8, -1
    xor     r9d, r9d
    mov     eax, SYS_MMAP
    syscall
    cmp     rax, -4095
    jae     .fail
    ret
.fail:
    xor     eax, eax
    ret

; int os_make_rx(void *ptr, size_t size) -> 0 ok, -1 fail
os_make_rx:
    mov     edx, PROT_READ | PROT_EXEC
    mov     eax, SYS_MPROTECT
    syscall
    test    rax, rax
    js      .fail
    xor     eax, eax
    ret
.fail:
    mov     rax, -1
    ret

; void os_free(void *ptr, size_t size)
os_free:
    test    rdi, rdi
    jz      .ret
    mov     eax, SYS_MUNMAP
    syscall
.ret:
    ret

; void *os_read_file(const char *path, size_t *out_size)
os_read_file:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 152            ; struct stat is 144 bytes on x86-64 Linux

    mov     r12, rsi            ; out_size

    xor     esi, esi            ; O_RDONLY
    xor     edx, edx
    mov     eax, SYS_OPEN
    syscall
    test    rax, rax
    js      .fail_open
    mov     rbx, rax            ; fd

    mov     rdi, rbx
    mov     rsi, rsp
    mov     eax, SYS_FSTAT
    syscall
    test    rax, rax
    js      .fail_close

    mov     r13, [rsp + 48]     ; st_size offset in x86-64 struct stat
    test    r13, r13
    js      .fail_close

    lea     rdi, [r13 + 1]
    call    os_alloc_rw
    test    rax, rax
    jz      .fail_close
    mov     r14, rax

    xor     r10, r10            ; total read
.read_loop:
    cmp     r10, r13
    jae     .read_done

    mov     rdi, rbx
    lea     rsi, [r14 + r10]
    mov     rdx, r13
    sub     rdx, r10
    mov     eax, SYS_READ
    syscall
    cmp     rax, -EINTR
    je      .read_loop
    test    rax, rax
    js      .fail_free
    jz      .read_done
    add     r10, rax
    jmp     .read_loop

.read_done:
    mov     [r12], r10
    mov     rdi, rbx
    mov     eax, SYS_CLOSE
    syscall

    mov     rax, r14
    add     rsp, 152
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

.fail_free:
    mov     rdi, r14
    lea     rsi, [r13 + 1]
    call    os_free
.fail_close:
    mov     rdi, rbx
    mov     eax, SYS_CLOSE
    syscall
.fail_open:
    xor     eax, eax
    add     rsp, 152
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; void os_write_stdout(const void *buf, size_t len)
os_write_stdout:
    mov     edx, 1
    jmp     write_all

; void os_write_stderr(const void *buf, size_t len)
os_write_stderr:
    mov     edx, 2

; Loop on partial writes and EINTR (piped stdout / signals).
; rdi = buf, rsi = len, edx = fd
write_all:
    mov     r8, rdi
    mov     r9, rsi
    mov     r10d, edx
.loop:
    test    r9, r9
    jz      .done
    mov     edi, r10d
    mov     rsi, r8
    mov     rdx, r9
    mov     eax, SYS_WRITE
    syscall
    cmp     rax, -EINTR
    je      .loop
    test    rax, rax
    jle     .done
    add     r8, rax
    sub     r9, rax
    jmp     .loop
.done:
    ret

; size_t os_read_stdin(void *buf, size_t len)
os_read_stdin:
    mov     r8, rdi
    mov     r9, rsi
.retry:
    xor     edi, edi
    mov     rsi, r8
    mov     rdx, r9
    mov     eax, SYS_READ
    syscall
    cmp     rax, -EINTR
    je      .retry
    test    rax, rax
    js      .eof
    ret
.eof:
    xor     eax, eax
    ret

; void os_exit(int code)
os_exit:
    mov     eax, SYS_EXIT
    syscall
