// Primitives C/asm pour le test JIT iOS. Voir jit_helpers.c pour le détail et les
// hypothèses marquées [À TESTER].
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Protocole StikDebug "universal" (source : StikDebug/StikJIT INTEGRATION.md).
// À n'appeler QUE lorsque le processus est débogué ET tracé (voir plus bas). Un brk sans
// débogueur attaché tue le processus — jp_install_trap_fallback() est un filet de sécurité.
//  - address = NULL : le débogueur alloue lui-même une région RX et renvoie son adresse.
//    C'est le chemin recommandé (sinon la page reste en RW et n'est jamais exécutable).
void *JIT26PrepareRegion(void *address, size_t length); // x16=1
void JIT26Detach(void);                                 // x16=0

// Le processus est-il en état CS_DEBUGGED ? (csops ; le drapeau reste levé après détachement)
bool jp_is_debugged(void);
// Un traceur est-il réellement attaché maintenant ? (sysctl P_TRACED). À exiger en plus de
// CS_DEBUGGED avant tout brk, sinon un brk peut partir sans personne en face.
bool jp_is_traced(void);

// À appeler une fois au tout début (lancement de l'app). Mémorise si un traceur était déjà
// attaché à ce moment-là.
void jp_capture_launch_state(void);
// Un débogueur était-il attaché DÈS le lancement ? C'est le cas de Xcode (lldb), qui ne sert
// pas le protocole 0xf00d et ferait planter l'app sur le brk. StikDebug, lui, s'attache après
// le lancement (depuis l'écran d'accueil). Sert à refuser le test sous Xcode.
bool jp_traced_at_launch(void);

// Filet de sécurité : intercepte un brk #0xf00d qui partirait sans débogueur (met x0=0 et
// saute l'instruction, au lieu de laisser le processus être tué). N'affecte aucun autre trap.
void jp_install_trap_fallback(void);

// Crée un alias inscriptible (RW) d'une région RX, pour écrire sans casser W^X (vm_remap).
void *jp_make_rw_alias(void *region, size_t length);

// Écrit un code arm64 qui renvoie 0x42 via l'alias RW, puis invalide le cache d'instructions.
void jp_write_return42(void *rw_alias, void *exec_addr);

// Appelle la région exécutable comme une fonction () -> int.
int jp_call(void *exec_addr);

// Diagnostic : protections de la région qui contient addr, encodées (cur & 7) | ((max & 7)<<3).
// Renvoie -1 en cas d'échec. Bits VM_PROT : 1=R, 2=W, 4=X.
int jp_region_prot(void *addr);

// Mémoire encore allouable au processus (os_proc_available_memory), en octets.
uint64_t jp_available_memory(void);

size_t jp_payload_size(void);

#ifdef __cplusplus
}
#endif
