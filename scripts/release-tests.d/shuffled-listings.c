/* The folder listings of one program in an order that a seed gives, for
 * scripts/release-tests shuffled-listings: a library that is loaded before
 * the C library (LD_PRELOAD) and takes the place of its readdir.
 *
 * A file system may list the entries of a folder in any order. Here the
 * order is that of a hash of the seed and the name, so that a run can be
 * done again. With the seed 0 folders come before files.
 *
 * The programs that the program starts do not load the library: they may be
 * built with another C library.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct entry {
  int file; /* with the seed 0: 0 for a folder, 1 for the rest */
  uint64_t hash;
  struct dirent *ent;
};

/* A folder that is open, all its entries read, and the next to give. */
struct listing {
  DIR *dir;
  struct entry *entries;
  size_t count, next;
  struct listing *rest;
};

static struct listing *open_listings;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t seed;
static struct dirent *(*real_readdir)(DIR *);
static int (*real_closedir)(DIR *);
static void (*real_rewinddir)(DIR *);

static void *need(const char *name) {
  void *found = dlsym(RTLD_NEXT, name);
  if (!found) {
    fprintf(stderr, "shuffled-listings: no %s\n", name);
    abort();
  }
  return found;
}

static void *must(void *memory) {
  if (!memory) abort();
  return memory;
}

static pthread_once_t once = PTHREAD_ONCE_INIT;

static void start(void) {
  const char *given = getenv("LISTING_SEED");
  if (!given) {
    fprintf(stderr, "shuffled-listings: LISTING_SEED is not set\n");
    abort();
  }
  seed = strtoull(given, NULL, 10);
  real_readdir = need("readdir");
  real_closedir = need("closedir");
  real_rewinddir = need("rewinddir");
  unsetenv("LD_PRELOAD");
}

/* Before main, so that no program is started with the library, and before
 * the first listing: libnuma lists a folder in a constructor of its own,
 * which may run before this one. */
__attribute__((constructor)) static void ready(void) { pthread_once(&once, start); }

/* FNV-1a, then the last step of MurmurHash3 to spread its bits */
static uint64_t hash(const char *name) {
  uint64_t h = 14695981039346656037ULL ^ (seed * 0x9e3779b97f4a7c15ULL);
  for (; *name; name++) h = (h ^ (unsigned char)*name) * 1099511628211ULL;
  h = (h ^ (h >> 33)) * 0xff51afd7ed558ccdULL;
  h = (h ^ (h >> 33)) * 0xc4ceb9fe1a85ec53ULL;
  return h ^ (h >> 33);
}

static int compare(const void *a, const void *b) {
  const struct entry *x = a, *y = b;
  if (x->file != y->file) return x->file - y->file;
  if (x->hash != y->hash) return x->hash < y->hash ? -1 : 1;
  return strcmp(x->ent->d_name, y->ent->d_name);
}

static struct listing *read_all(DIR *dir) {
  struct listing *l = must(calloc(1, sizeof *l));
  size_t room = 0;
  struct dirent *e;
  l->dir = dir;
  while ((e = real_readdir(dir))) {
    if (l->count == room) {
      room = room ? 2 * room : 64;
      l->entries = must(realloc(l->entries, room * sizeof *l->entries));
    }
    struct entry *to = &l->entries[l->count++];
    to->ent = must(malloc(e->d_reclen));
    memcpy(to->ent, e, e->d_reclen);
    to->hash = hash(e->d_name);
    to->file = seed == 0 && e->d_type != DT_DIR;
  }
  if (l->count) qsort(l->entries, l->count, sizeof *l->entries, compare);
  l->rest = open_listings;
  open_listings = l;
  return l;
}

/* Forget what was read of a folder. The lock is held. */
static void forget(DIR *dir) {
  for (struct listing **p = &open_listings; *p; p = &(*p)->rest)
    if ((*p)->dir == dir) {
      struct listing *l = *p;
      *p = l->rest;
      for (size_t i = 0; i < l->count; i++) free(l->entries[i].ent);
      free(l->entries);
      free(l);
      return;
    }
}

struct dirent *readdir(DIR *dir) {
  ready();
  pthread_mutex_lock(&lock);
  struct listing *l = open_listings;
  while (l && l->dir != dir) l = l->rest;
  if (!l) l = read_all(dir);
  struct dirent *found = l->next < l->count ? l->entries[l->next++].ent : NULL;
  pthread_mutex_unlock(&lock);
  return found;
}

/* The same function by its other name, on the 64-bit machines of the store */
struct dirent64 *readdir64(DIR *dir) { return (struct dirent64 *)readdir(dir); }

void rewinddir(DIR *dir) {
  ready();
  pthread_mutex_lock(&lock);
  forget(dir);
  real_rewinddir(dir);
  pthread_mutex_unlock(&lock);
}

int closedir(DIR *dir) {
  ready();
  pthread_mutex_lock(&lock);
  forget(dir);
  pthread_mutex_unlock(&lock);
  return real_closedir(dir);
}
