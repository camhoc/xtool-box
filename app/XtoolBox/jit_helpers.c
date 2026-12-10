// Primitives pour le test de faisabilité JIT sur iOS (phase 2, jalon J2.1).
//
// Ce que ce fichier fait : obtenir du débogueur (StikDebug) une région exécutable, y écrire
// un petit code arm64 via un alias inscriptible, et l'exécuter.
//
// Sources et incertitudes :
//  - Les helpers brk (JIT26PrepareRegion / JIT26Detach) sont repris de StikDebug/StikJIT
//    INTEGRATION.md (protocole "universal"). Passer NULL fait allouer la région RX par le
//    débogueur — chemin recommandé par l'analyse de madeira (docs/research/madeira-jit.md).
//  - CS_DEBUGGED (csops), P_TRACED (sysctl), alias RW (vm_remap) sont des primitives connues ;
//    leur comportement exact sur iOS 26 (TXM/SPTM) reste [À TESTER] sur appareil réel. Ce code
//    est un instrument de mesure, pas une preuve.
//  - mach_vm.h n'existe pas sur le SDK iOS public : on utilise les appels vm_*. Le chemin
//    mémoire est compilé pour appareil seulement ; sur simulateur, des souches (le test ne s'y
//    lance pas, voir App.swift).

#include "jit_helpers.h"
#include <TargetConditionals.h>
#include <unistd.h>
#include <string.h>
#include <sys/sysctl.h>
#include <os/proc.h>

// --- Protocole StikDebug (INTEGRATION.md) ------------------------------------------------
// Assembleur arm64 pur. La tranche x86_64 du simulateur ne les exécute jamais : souches.

#if defined(__arm64__) || defined(__aarch64__)

__attribute__((noinline, optnone, naked))
void JIT26Detach(void) {
    __asm__ volatile(
        "mov x16, #0\n"
        "brk #0xf00d\n"
        "ret\n"
    );
}

__attribute__((noinline, optnone, naked))
void *JIT26PrepareRegion(void *address, size_t length) {
    // address en x0 (NULL => le débogueur alloue), length en x1, résultat en x0.
    __asm__ volatile(
        "mov x16, #1\n"
        "brk #0xf00d\n"
        "ret\n"
    );
}

#else

void JIT26Detach(void) {}
void *JIT26PrepareRegion(void *address, size_t length) { (void)length; return address; }

#endif

// --- État du débogueur -------------------------------------------------------------------

// csops est un appel système privé mais stable.
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define JP_CS_OPS_STATUS 0
#define JP_CS_DEBUGGED   0x10000000u

bool jp_is_debugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), JP_CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return false;
    return (flags & JP_CS_DEBUGGED) != 0;
}

bool jp_is_traced(void) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return false;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

uint64_t jp_available_memory(void) { return (uint64_t)os_proc_available_memory(); }

static int g_traced_at_launch = -1;
void jp_capture_launch_state(void) {
    if (g_traced_at_launch < 0) g_traced_at_launch = jp_is_traced() ? 1 : 0;
}
bool jp_traced_at_launch(void) { return g_traced_at_launch == 1; }

// --- Code témoin -------------------------------------------------------------------------

// mov w0, #0x42 ; ret  (arm64, little-endian)
static const uint8_t kReturn42[] = { 0x40, 0x08, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 };
size_t jp_payload_size(void) { return sizeof(kReturn42); }

int jp_call(void *exec_addr) {
    int (*fn)(void) = (int (*)(void))exec_addr;
    return fn();
}

// --- Filet de sécurité SIGTRAP -----------------------------------------------------------
// Si un brk #0xf00d part sans débogueur, on met x0=0 et on saute l'instruction, au lieu de
// laisser le processus être tué. Limité à l'instruction exacte 0xd43e01a0 pour ne masquer
// aucun autre trap.

#if defined(__arm64__) || defined(__aarch64__)
#include <signal.h>
#include <sys/ucontext.h>

#define JP_BRK_F00D 0xd43e01a0u

static void jp_trap_handler(int sig, siginfo_t *si, void *uap) {
    (void)si;
    ucontext_t *uc = (ucontext_t *)uap;
    uint32_t *pc = (uint32_t *)uc->uc_mcontext->__ss.__pc;
    if (pc && *pc == JP_BRK_F00D) {
        uc->uc_mcontext->__ss.__x[0] = 0;   // renvoie NULL
        uc->uc_mcontext->__ss.__pc += 4;    // saute le brk
        return;
    }
    signal(sig, SIG_DFL);                   // pas le nôtre : laisse planter
}

void jp_install_trap_fallback(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = jp_trap_handler;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGTRAP, &sa, NULL);
}
#else
void jp_install_trap_fallback(void) {}
#endif

// --- Mémoire (appareil seulement) --------------------------------------------------------

#if TARGET_OS_SIMULATOR

void *jp_make_rw_alias(void *region, size_t length) { (void)region; (void)length; return 0; }
void jp_write_return42(void *rw_alias, void *exec_addr) { (void)rw_alias; (void)exec_addr; }
int jp_region_prot(void *addr) { (void)addr; return -1; }

#else

// mach_vm.h absent du SDK iOS public : appels vm_* (<mach/vm_map.h>, via <mach/mach.h>).
#include <mach/mach.h>
#include <libkern/OSCacheControl.h>

void *jp_make_rw_alias(void *region, size_t length) {
    vm_address_t alias = 0;
    vm_prot_t cur = 0, max = 0;
    kern_return_t kr = vm_remap(
        mach_task_self(), &alias, length, 0, VM_FLAGS_ANYWHERE,
        mach_task_self(), (vm_address_t)(uintptr_t)region, FALSE,
        &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) return 0;
    if (vm_protect(mach_task_self(), alias, length, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        return 0;
    }
    return (void *)(uintptr_t)alias;
}

void jp_write_return42(void *rw_alias, void *exec_addr) {
    memcpy(rw_alias, kReturn42, sizeof(kReturn42));
    sys_icache_invalidate(exec_addr, sizeof(kReturn42));
}

int jp_region_prot(void *addr) {
    vm_address_t a = (vm_address_t)(uintptr_t)addr;
    vm_size_t sz = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj;
    if (vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64,
                     (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) {
        return -1;
    }
    return (int)((info.protection & 7) | ((info.max_protection & 7) << 3));
}

#endif
