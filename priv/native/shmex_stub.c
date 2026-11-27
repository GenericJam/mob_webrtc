/* unifex's payload.c handles both binary and shared-memory (shmex) payloads.
 * ex_dtls and ex_libsrtp only allocate UNIFEX_PAYLOAD_BINARY, and Android's
 * bionic has no shm_open, so the shared-memory half is stubbed out: a term is
 * never a Shmex, and every shm operation fails. A NIF that starts passing
 * Shmex structs gets an error instead of memory it can't map. */
#include <shmex/shmex.h>

int shmex_get_from_term(ErlNifEnv *env, ERL_NIF_TERM record, Shmex *payload) {
  (void)env;
  (void)record;
  (void)payload;
  return 0;
}

void shmex_init(ErlNifEnv *env, Shmex *payload, unsigned capacity) {
  (void)env;
  payload->name = NULL;
  payload->size = 0;
  payload->capacity = capacity;
  payload->mapped_memory = NULL;
}

ShmexLibResult shmex_allocate(ErlNifEnv *env, ErlNifResourceType *guard_type,
                              Shmex *payload) {
  (void)env;
  (void)guard_type;
  (void)payload;
  return SHMEX_ERROR_SHM_OPEN;
}

ShmexLibResult shmex_open_and_mmap(Shmex *payload) {
  (void)payload;
  return SHMEX_ERROR_SHM_OPEN;
}

ShmexLibResult shmex_set_capacity(Shmex *payload, size_t capacity) {
  (void)payload;
  (void)capacity;
  return SHMEX_ERROR_SHM_OPEN;
}

void shmex_unmap(Shmex *payload) { (void)payload; }

void shmex_release(Shmex *payload) { (void)payload; }

void shmex_guard_destructor(ErlNifEnv *env, void *resource) {
  (void)env;
  (void)resource;
}

ERL_NIF_TERM shmex_make_term(ErlNifEnv *env, Shmex *payload) {
  (void)payload;
  return enif_make_badarg(env);
}
