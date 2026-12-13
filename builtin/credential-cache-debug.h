/*
 * drop!: diagnostics for the hang of t0301-credential-cache.sh on
 * Windows, shared by "git credential-cache" and its daemon.
 *
 * CC_TRACE() records one step of the exchange between the two in the
 * Trace2 event stream (category "cc-debug"), without clobbering errno,
 * which the callers inspect.
 *
 * On Windows, when GIT_TEST_CC_WATCHDOG is set to a number of seconds, a
 * watchdog thread looks at the socket whenever an exchange is still not
 * over after that long (half as long in the daemon): which step the main
 * thread is in, whether select() reports the socket as readable, how many
 * bytes are queued, what WSAPoll() reports and, if that is the end of
 * the connection, what a MSG_PEEK returns. None of these can block. It
 * records the answers, then cancels the pending I/O on the socket with
 * CancelIoEx(), which makes a blocked read fail, so that the test can go
 * on. It does so at most five times per exchange.
 */
#ifndef CREDENTIAL_CACHE_DEBUG_H
#define CREDENTIAL_CACHE_DEBUG_H

#include "parse.h"
#include "trace2.h"

#define CC_TRACE(key, value) do { \
	int cc_trace_saved_errno = errno; \
	trace2_data_intmax("cc-debug", NULL, (key), (intmax_t)(value)); \
	errno = cc_trace_saved_errno; \
} while (0)

/* What the main thread is doing, as reported by the watchdog. */
enum cc_step {
	CC_STEP_NONE = 0,
	CC_STEP_CONNECT = 1,
	CC_STEP_WRITE = 2,
	CC_STEP_SHUTDOWN = 3,
	CC_STEP_WAIT = 4,	/* client: in wait_for_daemon() */
	CC_STEP_READ = 5,	/* client: reading the answer */
	CC_STEP_REQUEST = 6,	/* daemon: reading the request */
	CC_STEP_SERVE = 7,	/* daemon: answering */
};

#ifdef GIT_WINDOWS_NATIVE

struct cc_watchdog {
	HANDLE thread;
	HANDLE done;
	const char *who;
	DWORD ms;
	volatile LONG fd;
	volatile LONG step;
};

static inline void cc_watchdog_trace(struct cc_watchdog *w, const char *what,
				     intmax_t value)
{
	char key[64];

	xsnprintf(key, sizeof(key), "%s/watchdog-%s", w->who, what);
	trace2_data_intmax("cc-debug", NULL, key, value);
}

static DWORD WINAPI cc_watchdog_run(void *data)
{
	struct cc_watchdog *w = data;
	int fired = 0;

	while (fired < 5 &&
	       WaitForSingleObject(w->done, w->ms) == WAIT_TIMEOUT) {
		struct timeval tv0 = { 0, 0 };
		fd_set fds;
		u_long queued = 0;
		WSAPOLLFD pfd;
		SOCKET s;
		char c;
		int fd = w->fd, ret;

		if (!fired++)
			trace2_thread_start("cc-watchdog");
		cc_watchdog_trace(w, "step", w->step);
		if (fd < 0)
			continue;
		s = (SOCKET)_get_osfhandle(fd);

		FD_ZERO(&fds);
		FD_SET(s, &fds);
		ret = select(0, &fds, NULL, NULL, &tv0);
		cc_watchdog_trace(w, "select",
				  ret < 0 ? -(intmax_t)WSAGetLastError() : ret);
		if (ioctlsocket(s, FIONREAD, &queued))
			cc_watchdog_trace(w, "fionread",
					  -(intmax_t)WSAGetLastError());
		else
			cc_watchdog_trace(w, "fionread", queued);
		/*
		 * Winsock's own POLL* values (compat/poll/poll.h replaces
		 * them): POLLRDNORM 0x100, POLLHUP 0x2, POLLERR 0x1.
		 */
		memset(&pfd, 0, sizeof(pfd));
		pfd.fd = s;
		pfd.events = 0x100;
		ret = WSAPoll(&pfd, 1, 0);
		cc_watchdog_trace(w, "wsapoll", ret < 0 ?
				  -(intmax_t)WSAGetLastError() : pfd.revents);
		/*
		 * Peek only at a connection that has ended: otherwise, the
		 * blocking socket could make the peek wait.
		 */
		if (ret > 0 && (pfd.revents & 0x3)) {
			ret = recv(s, &c, 1, MSG_PEEK);
			cc_watchdog_trace(w, "peek", ret < 0 ?
					  -(intmax_t)WSAGetLastError() : ret);
		}
		ret = CancelIoEx((HANDLE)s, NULL);
		cc_watchdog_trace(w, "cancel",
				  ret ? 0 : -(intmax_t)GetLastError());
	}
	if (fired)
		trace2_thread_exit();
	return 0;
}

static inline void cc_watchdog_start(struct cc_watchdog *w, const char *who,
				     unsigned divisor)
{
	unsigned long seconds = git_env_ulong("GIT_TEST_CC_WATCHDOG", 0);

	memset(w, 0, sizeof(*w));
	w->fd = -1;
	if (!seconds)
		return;
	w->who = who;
	w->ms = seconds * 1000 / divisor;
	w->done = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (!w->done)
		return;
	w->thread = CreateThread(NULL, 0, cc_watchdog_run, w, 0, NULL);
	if (!w->thread) {
		CloseHandle(w->done);
		w->done = NULL;
	}
}

static inline void cc_watchdog_set(struct cc_watchdog *w, int fd,
				   enum cc_step step)
{
	if (fd >= 0)
		InterlockedExchange(&w->fd, fd);
	InterlockedExchange(&w->step, step);
}

static inline void cc_watchdog_stop(struct cc_watchdog *w)
{
	if (!w->thread)
		return;
	SetEvent(w->done);
	WaitForSingleObject(w->thread, INFINITE);
	CloseHandle(w->thread);
	CloseHandle(w->done);
	w->thread = w->done = NULL;
}

#else

struct cc_watchdog {
	int unused;
};

static inline void cc_watchdog_start(struct cc_watchdog *w UNUSED,
				     const char *who UNUSED,
				     unsigned divisor UNUSED)
{
}

static inline void cc_watchdog_set(struct cc_watchdog *w UNUSED,
				   int fd UNUSED, enum cc_step step UNUSED)
{
}

static inline void cc_watchdog_stop(struct cc_watchdog *w UNUSED)
{
}

#endif

#endif /* CREDENTIAL_CACHE_DEBUG_H */
