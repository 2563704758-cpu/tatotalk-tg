// TatoTalk arm64e PAC shim for pthread_create.
//
// Terminus (kaslr_slide.c, duo_milestone.m, remotecall.m) and other C code in the
// main executable create threads with function pointers that can arrive unsigned;
// arm64e libsystem_pthread authenticates the start routine (blraaz) and would fail
// with EXC_ARM_PAC_FAIL.  Define pthread_create in this image so those calls resolve
// to this shim: strip any existing signature and re-sign the start routine with the
// plain function-pointer schema (IA, 0) before calling the real libsystem function.
//
// (The Rust mtproto-ffi library has its own copy of this shim for threads it spawns
// from TelegramUIFramework; a main-executable definition is only visible to code
// linked into the main executable, i.e. TatoTalk/Terminus.)
#import <Foundation/Foundation.h>
#import <pthread.h>
#import <dlfcn.h>
#import <ptrauth.h>
#import <stdint.h>

typedef int (*tt_pthread_create_fn)(pthread_t *, const pthread_attr_t *,
                                    void *(*)(void *), void *);

int pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                   void *(*start_routine)(void *), void *arg) {
    static tt_pthread_create_fn real_impl = NULL;
    if (real_impl == NULL) {
        void *sym = dlsym(RTLD_NEXT, "pthread_create");
        if (sym == NULL) {
            return 1;
        }
        void *stripped = ptrauth_strip(sym, ptrauth_key_function_pointer);
        real_impl = (tt_pthread_create_fn)ptrauth_sign_unauthenticated(
            stripped, ptrauth_key_function_pointer, 0);
    }
    void *(*signed_start)(void *) = NULL;
    if (start_routine != NULL) {
        void *stripped = ptrauth_strip((void *)start_routine, ptrauth_key_function_pointer);
        signed_start = (void *(*)(void *))ptrauth_sign_unauthenticated(
            stripped, ptrauth_key_function_pointer, 0);
    }
    return real_impl(thread, attr, signed_start, arg);
}
