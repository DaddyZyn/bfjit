; Win64 kernel32 backend (zero CRT)
; Internal ABI: rdi, rsi, rdx -> rax. Callee-saved: rbx, rbp, r12-r15.

default rel

extern ExitProcess
extern GetStdHandle
extern GetCommandLineA
extern CreateFileA
extern GetFileSizeEx
extern ReadFile
extern WriteFile
extern CloseHandle
extern VirtualAlloc
extern VirtualProtect
extern VirtualFree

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

STD_INPUT_HANDLE        equ -10
STD_OUTPUT_HANDLE       equ -11
STD_ERROR_HANDLE        equ -12

GENERIC_READ            equ 0x80000000
FILE_SHARE_READ         equ 1
OPEN_EXISTING           equ 3
FILE_ATTRIBUTE_NORMAL   equ 0x80
INVALID_HANDLE_VALUE    equ -1

MEM_COMMIT              equ 0x1000
MEM_RESERVE             equ 0x2000
MEM_RELEASE             equ 0x8000
PAGE_READWRITE          equ 0x04
PAGE_EXECUTE_READ       equ 0x20

section .bss
h_stdin     resq 1
h_stdout    resq 1
h_stderr    resq 1
arg_buf     resb 1024

section .text

_start:
    ; Win64 entry: rsp is 8-byte aligned (misaligned for calls), sub 40 fixes alignment + shadow space
    sub     rsp, 40

    mov     ecx, STD_INPUT_HANDLE
    call    GetStdHandle
    mov     [h_stdin], rax

    mov     ecx, STD_OUTPUT_HANDLE
    call    GetStdHandle
    mov     [h_stdout], rax

    mov     ecx, STD_ERROR_HANDLE
    call    GetStdHandle
    mov     [h_stderr], rax

    call    GetCommandLineA
    mov     rdi, rax
    call    parse_args          ; rax = path_or_null, edx = dump_flag
    mov     rdi, rax
    mov     esi, edx
    call    bfjit_main

    mov     ecx, eax
    call    ExitProcess

; Extract optional "-d" flag and filename from Win32 raw command line into arg_buf.
; Returns rax = pointer to arg_buf (or 0), edx = dump_flag (0 or 1).
parse_args:
    mov     rsi, rdi
    xor     r8d, r8d            ; dump_flag
    test    rsi, rsi
    jz      .none

    ; skip program name (may be quoted)
    cmp     byte [rsi], '"'
    jne     .skip_unquoted
    inc     rsi
.skip_quoted:
    mov     al, [rsi]
    test    al, al
    jz      .none
    inc     rsi
    cmp     al, '"'
    jne     .skip_quoted
    jmp     .next_arg

.skip_unquoted:
    mov     al, [rsi]
    test    al, al
    jz      .none
    cmp     al, ' '
    je      .next_arg
    cmp     al, 9
    je      .next_arg
    inc     rsi
    jmp     .skip_unquoted

.next_arg:
.skip_ws:
    mov     al, [rsi]
    test    al, al
    jz      .none
    cmp     al, ' '
    je      .adv_ws
    cmp     al, 9
    je      .adv_ws
    jmp     .copy_arg
.adv_ws:
    inc     rsi
    jmp     .skip_ws

.copy_arg:
    lea     rdi, [arg_buf]
    mov     rcx, 1023
    xor     edx, edx            ; dl = in_quotes
    cmp     byte [rsi], '"'
    jne     .copy_loop
    mov     dl, 1
    inc     rsi

.copy_loop:
    mov     al, [rsi]
    test    al, al
    jz      .tok_done
    test    dl, dl
    jz      .check_space
    cmp     al, '"'
    jne     .store
    inc     rsi
    jmp     .tok_done
.check_space:
    cmp     al, ' '
    je      .tok_done
    cmp     al, 9
    je      .tok_done
.store:
    mov     [rdi], al
    inc     rdi
    inc     rsi
    dec     rcx
    jnz     .copy_loop

.tok_done:
    mov     byte [rdi], 0
    lea     rax, [arg_buf]
    cmp     byte [rax], 0
    je      .none
    test    r8d, r8d
    jnz     .ret_ok
    cmp     word [rax], 0x642D  ; "-d"
    jne     .ret_ok
    cmp     byte [rax + 2], 0
    jne     .ret_ok
    mov     r8d, 1
    jmp     .next_arg

.ret_ok:
    mov     edx, r8d
    ret

.none:
    xor     eax, eax
    mov     edx, r8d
    ret

; void *os_alloc_rw(size_t size)
os_alloc_rw:
    sub     rsp, 40
    xor     ecx, ecx
    mov     rdx, rdi
    mov     r8d, MEM_COMMIT | MEM_RESERVE
    mov     r9d, PAGE_READWRITE
    call    VirtualAlloc
    add     rsp, 40
    ret

; int os_make_rx(void *ptr, size_t size) -> 0 ok, -1 fail
os_make_rx:
    sub     rsp, 56             ; 32 shadow + 8 old_prot + 16 pad
    mov     rcx, rdi
    mov     rdx, rsi
    mov     r8d, PAGE_EXECUTE_READ
    lea     r9, [rsp + 32]
    call    VirtualProtect
    add     rsp, 56
    test    eax, eax
    jz      .fail
    xor     eax, eax
    ret
.fail:
    mov     rax, -1
    ret

; void os_free(void *ptr, size_t size)
os_free:
    test    rdi, rdi
    jz      .ret
    sub     rsp, 40
    mov     rcx, rdi
    xor     edx, edx
    mov     r8d, MEM_RELEASE
    call    VirtualFree
    add     rsp, 40
.ret:
    ret

; void *os_read_file(const char *path, size_t *out_size)
os_read_file:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 88             ; 32 shadow + 24 stack args + locals + align

    mov     r12, rsi            ; out_size

    mov     rcx, rdi
    mov     edx, GENERIC_READ
    mov     r8d, FILE_SHARE_READ
    xor     r9d, r9d
    mov     dword [rsp + 32], OPEN_EXISTING
    mov     dword [rsp + 40], FILE_ATTRIBUTE_NORMAL
    mov     qword [rsp + 48], 0
    call    CreateFileA
    cmp     rax, INVALID_HANDLE_VALUE
    je      .fail_open
    mov     rbx, rax            ; file handle

    mov     rcx, rbx
    lea     rdx, [rsp + 64]     ; LARGE_INTEGER size
    call    GetFileSizeEx
    test    eax, eax
    jz      .fail_close

    mov     r13, [rsp + 64]     ; file size
    test    r13, r13
    js      .fail_close

    ; alloc size + 1 so caller can treat it safely even if 0 bytes
    lea     rdi, [r13 + 1]
    call    os_alloc_rw
    test    rax, rax
    jz      .fail_close
    mov     r14, rax            ; buffer

    ; read loop (handles >4GB or partial reads)
    xor     r10, r10            ; total read
    mov     [rsp + 72], r10
.read_loop:
    mov     rax, [rsp + 72]
    cmp     rax, r13
    jae     .read_done

    mov     rcx, rbx
    lea     rdx, [r14 + rax]
    mov     r8, r13
    sub     r8, rax
    mov     r9d, 0x40000000
    cmp     r8, r9
    cmova   r8, r9
    lea     r9, [rsp + 56]      ; DWORD bytes_read
    mov     qword [rsp + 32], 0
    call    ReadFile
    test    eax, eax
    jz      .fail_free

    mov     eax, [rsp + 56]
    test    eax, eax
    jz      .read_done
    add     [rsp + 72], rax
    jmp     .read_loop

.read_done:
    mov     rcx, rbx
    call    CloseHandle

    mov     rax, [rsp + 72]
    mov     [r12], rax
    mov     rax, r14
    add     rsp, 88
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

.fail_free:
    mov     rdi, r14
    xor     esi, esi
    call    os_free
.fail_close:
    mov     rcx, rbx
    call    CloseHandle
.fail_open:
    xor     eax, eax
    add     rsp, 88
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; void os_write_stdout(const void *buf, size_t len)
os_write_stdout:
    mov     rax, [h_stdout]
    jmp     write_handle

; void os_write_stderr(const void *buf, size_t len)
os_write_stderr:
    mov     rax, [h_stderr]
    jmp     write_handle

write_handle:
    sub     rsp, 56
    mov     rcx, rax
    mov     rdx, rdi
    mov     r8d, esi
    lea     r9, [rsp + 40]      ; lpNumberOfBytesWritten
    mov     qword [rsp + 32], 0
    call    WriteFile
    add     rsp, 56
    ret

; size_t os_read_stdin(void *buf, size_t len)
os_read_stdin:
    sub     rsp, 56
    mov     dword [rsp + 40], 0
    mov     rcx, [h_stdin]
    mov     rdx, rdi
    mov     r8d, esi
    lea     r9, [rsp + 40]
    mov     qword [rsp + 32], 0
    call    ReadFile
    test    eax, eax
    jz      .eof
    mov     eax, [rsp + 40]
    add     rsp, 56
    ret
.eof:
    xor     eax, eax
    add     rsp, 56
    ret

; void os_exit(int code)
os_exit:
    sub     rsp, 40
    mov     ecx, edi
    call    ExitProcess
