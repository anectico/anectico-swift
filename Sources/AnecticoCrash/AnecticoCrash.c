#include "AnecticoCrash.h"

#include <execinfo.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const int kSignals[ANECTICO_CRASH_SIGNAL_COUNT] = {
    SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP,
};

#define ANECTICO_CRASH_ALTSTACK_SIZE (SIGSTKSZ * 2)

static int g_fd = -1;
static void *g_frames[ANECTICO_CRASH_MAX_FRAMES];
typedef struct {
  stack_t previous;
  void *memory;
} AnecticoThreadStack;
static pthread_key_t g_stack_key;
static pthread_once_t g_stack_key_once = PTHREAD_ONCE_INIT;
static int g_stack_key_error = 0;

static bool release_thread_stack(AnecticoThreadStack *owned) {
  stack_t current;
  if (sigaltstack(NULL, &current) != 0 || (current.ss_flags & SS_ONSTACK)) {
    return false;
  }
  stack_t previous = owned->previous;
  const size_t minimum_stack_size = (size_t)MINSIGSTKSZ;
  if ((previous.ss_flags & SS_DISABLE) && previous.ss_size < minimum_stack_size) {
    previous.ss_size = minimum_stack_size;
  }
  if (current.ss_sp == owned->memory &&
      sigaltstack(&previous, NULL) != 0) {
    return false;
  }
  free(owned->memory);
  free(owned);
  return true;
}

static bool relinquish_thread_stack(AnecticoThreadStack *owned) {
  if (pthread_setspecific(g_stack_key, NULL) != 0) {
    return false;
  }
  if (!release_thread_stack(owned)) {
    (void)pthread_setspecific(g_stack_key, owned);
    return false;
  }
  return true;
}

static void destroy_thread_stack(void *value) {
  (void)release_thread_stack((AnecticoThreadStack *)value);
}

static void create_stack_key(void) {
  g_stack_key_error = pthread_key_create(&g_stack_key, destroy_thread_stack);
}

bool anectico_crash_prepare_current_thread(void) {
  if (pthread_once(&g_stack_key_once, create_stack_key) != 0 ||
      g_stack_key_error != 0) {
    return false;
  }
  stack_t current;
  if (sigaltstack(NULL, &current) != 0) {
    return false;
  }
  AnecticoThreadStack *owned = pthread_getspecific(g_stack_key);
  if (owned != NULL) {
    if (current.ss_sp == owned->memory && !(current.ss_flags & SS_DISABLE)) {
      return true;
    }
    if (!relinquish_thread_stack(owned)) {
      return false;
    }
  }
  if (!(current.ss_flags & SS_DISABLE)) {
    return true;
  }
  owned = calloc(1, sizeof(*owned));
  if (owned == NULL) {
    return false;
  }
  owned->memory = malloc(ANECTICO_CRASH_ALTSTACK_SIZE);
  if (owned->memory == NULL) {
    free(owned);
    return false;
  }
  owned->previous = current;
  stack_t next = {0};
  next.ss_sp = owned->memory;
  next.ss_size = ANECTICO_CRASH_ALTSTACK_SIZE;
  if (sigaltstack(&next, NULL) != 0) {
    free(owned->memory);
    free(owned);
    return false;
  }
  if (pthread_setspecific(g_stack_key, owned) != 0) {
    (void)release_thread_stack(owned);
    return false;
  }
  return true;
}

bool anectico_crash_restore_current_thread(void) {
  if (pthread_once(&g_stack_key_once, create_stack_key) != 0 ||
      g_stack_key_error != 0) {
    return false;
  }
  AnecticoThreadStack *owned = pthread_getspecific(g_stack_key);
  if (owned == NULL) {
    return true;
  }
  return relinquish_thread_stack(owned);
}
static struct sigaction g_previous[ANECTICO_CRASH_SIGNAL_COUNT];
static volatile int g_handled = 0;
static bool g_installed = false;
#define ANECTICO_CRASH_ABORT_SUPPRESS_WINDOW_SECONDS 5

static volatile sig_atomic_t g_suppress_next_abort = 0;
static volatile time_t g_suppress_abort_deadline = 0;

static bool anectico_crash_should_suppress_abort(int signo, time_t now) {
  return (signo == SIGABRT) && g_suppress_next_abort &&
         (now <= g_suppress_abort_deadline);
}

static void anectico_crash_handler(int signo, siginfo_t *info, void *uctx) {
  (void)info;
  (void)uctx;

  if (__sync_lock_test_and_set(&g_handled, 1)) {
    signal(signo, SIG_DFL);
    raise(signo);
    return;
  }

  bool suppressed = anectico_crash_should_suppress_abort(signo, time(NULL));
  g_suppress_next_abort = 0;
  g_suppress_abort_deadline = 0;

  struct timespec occurred;
  bool has_time = clock_gettime(CLOCK_REALTIME, &occurred) == 0;
  if (!has_time) {
    occurred.tv_sec = time(NULL);
    occurred.tv_nsec = 0;
    has_time = occurred.tv_sec > 0;
  }
  if (g_fd >= 0 && !suppressed) {
    int count = backtrace(g_frames, ANECTICO_CRASH_MAX_FRAMES);
    if (count < 0) {
      count = 0;
    }

    uint32_t header[4];
    header[0] = ANECTICO_CRASH_MAGIC;
    header[1] = ANECTICO_CRASH_VERSION;
    header[2] = (uint32_t)signo;
    header[3] = (uint32_t)count;
    ssize_t ignored = write(g_fd, header, sizeof(header));
    (void)ignored;

    uint64_t occurred_nanos =
        has_time ? (uint64_t)occurred.tv_sec * 1000000000ULL +
                       (uint64_t)occurred.tv_nsec
                 : 0;
    ignored = write(g_fd, &occurred_nanos, sizeof(occurred_nanos));
    (void)ignored;

    for (int i = 0; i < count; i++) {
      uint64_t pc = (uint64_t)(uintptr_t)g_frames[i];
      ignored = write(g_fd, &pc, sizeof(pc));
      (void)ignored;
    }
    fsync(g_fd);
  }

  for (int i = 0; i < ANECTICO_CRASH_SIGNAL_COUNT; i++) {
    if (kSignals[i] == signo) {
      sigaction(signo, &g_previous[i], NULL);
      break;
    }
  }
  raise(signo);
}

bool anectico_crash_install(const char *path) {
  if (path == NULL) {
    return false;
  }

  g_fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (g_fd < 0) {
    return false;
  }

  if (!anectico_crash_prepare_current_thread()) {
    close(g_fd);
    g_fd = -1;
    return false;
  }

  void *warmup[4];
  (void)backtrace(warmup, 4);

  struct sigaction action;
  memset(&action, 0, sizeof(action));
  sigemptyset(&action.sa_mask);
  action.sa_flags = SA_SIGINFO | SA_ONSTACK;
  action.sa_sigaction = anectico_crash_handler;

  bool ok = true;
  for (int i = 0; i < ANECTICO_CRASH_SIGNAL_COUNT; i++) {
    if (sigaction(kSignals[i], &action, &g_previous[i]) != 0) {
      ok = false;
    }
  }
  g_installed = true;
  return ok;
}

void anectico_crash_note_exception_handled(void) {
  g_suppress_abort_deadline =
      time(NULL) + ANECTICO_CRASH_ABORT_SUPPRESS_WINDOW_SECONDS;
  g_suppress_next_abort = 1;
}

#ifdef ANECTICO_CRASH_TESTING
void anectico_crash_test_set_suppression(time_t deadline) {
  g_suppress_abort_deadline = deadline;
  g_suppress_next_abort = (deadline != 0) ? 1 : 0;
}

bool anectico_crash_test_should_suppress_abort(int signo, time_t now) {
  return anectico_crash_should_suppress_abort(signo, now);
}

int anectico_crash_test_run_abort_child(const char *path) {
  pid_t child = fork();
  if (child < 0) {
    return -1;
  }
  if (child == 0) {
    anectico_crash_test_set_suppression(0);
    if (!anectico_crash_install(path)) {
      _exit(120);
    }
    abort();
  }

  int status = 0;
  if (waitpid(child, &status, 0) != child || !WIFSIGNALED(status)) {
    return -2;
  }
  return WTERMSIG(status);
}

static volatile unsigned int g_overflow_limit = 0xffffffffu;
static const char *g_overflow_path;
static bool g_overflow_prepare_worker;

static __attribute__((noinline)) void overflow_test_stack(unsigned int depth) {
  volatile char frame[4096];
  memset((void *)frame, (int)depth, sizeof(frame));
  if (depth < g_overflow_limit) {
    overflow_test_stack(depth + 1);
  }
  frame[0] = 1;
}

static void *overflow_test_worker(void *unused) {
  (void)unused;
  if (g_overflow_prepare_worker && !anectico_crash_prepare_current_thread()) {
    _exit(122);
  }
  if (!g_overflow_prepare_worker) {
    stack_t unprepared = {0};
    unprepared.ss_flags = SS_DISABLE;
    unprepared.ss_size = MINSIGSTKSZ;
    if (sigaltstack(&unprepared, NULL) != 0) {
      _exit(123);
    }
  }
  stack_t current;
  if (sigaltstack(NULL, &current) != 0) {
    _exit(124);
  }
  bool disabled = (current.ss_flags & SS_DISABLE) != 0;
  if (disabled == g_overflow_prepare_worker) {
    _exit(125);
  }
  overflow_test_stack(0);
  return NULL;
}

int anectico_crash_test_run_overflow_child(const char *path, bool on_worker,
                                           bool prepare_worker) {
  pid_t child = fork();
  if (child < 0) {
    return -1;
  }
  if (child == 0) {
    alarm(5);
    anectico_crash_test_set_suppression(0);
    g_overflow_path = path;
    g_overflow_prepare_worker = prepare_worker;
    if (!anectico_crash_install(g_overflow_path)) {
      _exit(120);
    }
    if (!on_worker) {
      overflow_test_stack(0);
    } else {
      pthread_attr_t attr;
      pthread_t worker;
      if (pthread_attr_init(&attr) != 0 ||
          pthread_attr_setstacksize(&attr, 65536) != 0 ||
          pthread_create(&worker, &attr, overflow_test_worker, NULL) != 0) {
        _exit(121);
      }
      pthread_attr_destroy(&attr);
      pthread_join(worker, NULL);
    }
    _exit(123);
  }
  int status = 0;
  if (waitpid(child, &status, 0) != child || !WIFSIGNALED(status)) {
    return -2;
  }
  return WTERMSIG(status);
}

#endif

void anectico_crash_uninstall(void) {
  if (!g_installed) {
    (void)anectico_crash_restore_current_thread();
    return;
  }
  for (int i = 0; i < ANECTICO_CRASH_SIGNAL_COUNT; i++) {
    sigaction(kSignals[i], &g_previous[i], NULL);
  }
  g_installed = false;
  if (g_fd >= 0) {
    close(g_fd);
    g_fd = -1;
  }
  __sync_lock_release(&g_handled);
  g_suppress_next_abort = 0;
  g_suppress_abort_deadline = 0;
  (void)anectico_crash_restore_current_thread();
}
