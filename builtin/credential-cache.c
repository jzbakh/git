#include "builtin.h"
#include "credential.h"
#include "gettext.h"
#include "parse-options.h"
#include "path.h"
#include "strbuf.h"
#include "write-or-die.h"

#ifndef NO_UNIX_SOCKETS

#include "unix-socket.h"
#include "run-command.h"
#include "credential-cache-debug.h"

#define FLAG_SPAWN 0x1
#define FLAG_RELAY 0x2

/* drop!: the watchdog of the exchange in progress */
static struct cc_watchdog cc_wd;

/*
 * drop!: with GIT_TEST_CC_OLD_CLIENT, talk to the daemon as before the
 * fix (no empty line at the end of the request, a blocking read without
 * waiting in select() first), to compare both in the same build.
 */
static int cc_old_client(void)
{
	static int old = -1;

	if (old < 0)
		old = git_env_bool("GIT_TEST_CC_OLD_CLIENT", 0);
	return old;
}

/*
 * drop!: with GIT_TEST_CC_NO_WAIT, end the request with an empty line
 * as the fix does, but read the answer as before the fix (a blocking
 * read without waiting in select() first), to find out whether the
 * empty line alone is enough.
 */
static int cc_no_wait(void)
{
	static int no_wait = -1;

	if (no_wait < 0)
		no_wait = git_env_bool("GIT_TEST_CC_NO_WAIT", 0);
	return no_wait;
}

#ifdef GIT_WINDOWS_NATIVE

static int connection_closed(int error)
{
	return (error == EINVAL);
}

static int connection_fatally_broken(int error)
{
	return (error != ENOENT) && (error != ENETDOWN) && (error != ECONNREFUSED);
}

/*
 * Windows' AF_UNIX sockets can fail to complete a read that is already
 * waiting when the peer closes the connection, even though the socket
 * itself knows about it: polling it reports the end of the connection,
 * and a new read returns 0 at once. Wait in select() until the next
 * read can complete at once, waking up every second in case select()
 * misses the end of the connection, too.
 */
static void wait_for_daemon(int fd)
{
	SOCKET s = (SOCKET)_get_osfhandle(fd);

	for (;;) {
		fd_set fds;
		struct timeval tv = { 1, 0 };

		FD_ZERO(&fds);
		FD_SET(s, &fds);
		/* readable, or an error that the read will report */
		if (select(0, &fds, NULL, NULL, &tv))
			return;
		CC_TRACE("client/wait-timeout", 1);
	}
}

#else

static int connection_closed(int error)
{
	return error == ECONNRESET || error == ECONNABORTED;
}

static int connection_fatally_broken(int error)
{
	return (error != ENOENT) && (error != ECONNREFUSED);
}

static void wait_for_daemon(int fd UNUSED)
{
}

#endif

static int send_request(const char *socket, const struct strbuf *out)
{
	int got_data = 0, rc, reads = 0;
	int fd;

	cc_watchdog_start(&cc_wd, "client", 1);
	cc_watchdog_set(&cc_wd, -1, CC_STEP_CONNECT);
	fd = unix_stream_connect(socket, 0);
	CC_TRACE("client/connect", fd < 0 ? -errno : fd);
	if (fd < 0) {
		cc_watchdog_stop(&cc_wd);
		return -1;
	}

	cc_watchdog_set(&cc_wd, fd, CC_STEP_WRITE);
	rc = write_in_full(fd, out->buf, out->len);
	CC_TRACE("client/write", rc < 0 ? -errno : rc);
	if (rc < 0)
		die_errno("unable to write to cache daemon");
	cc_watchdog_set(&cc_wd, fd, CC_STEP_SHUTDOWN);
	rc = shutdown(fd, SHUT_WR);
	CC_TRACE("client/shutdown", rc < 0 ? -errno : rc);

	while (1) {
		char in[1024];
		int r;

		if (!cc_old_client() && !cc_no_wait()) {
			cc_watchdog_set(&cc_wd, fd, CC_STEP_WAIT);
			wait_for_daemon(fd);
		}
		cc_watchdog_set(&cc_wd, fd, CC_STEP_READ);
		CC_TRACE("client/read-begin", ++reads);
		if (cc_old_client() || cc_no_wait())
			r = read_in_full(fd, in, sizeof(in));
		else
			r = xread(fd, in, sizeof(in));
		CC_TRACE("client/read", r < 0 ? -errno : r);
		if (r == 0 || (r < 0 && connection_closed(errno)))
			break;
		if (r < 0)
			die_errno("read error from cache daemon");
		write_or_die(1, in, r);
		got_data = 1;
	}
	cc_watchdog_stop(&cc_wd);
	rc = close(fd);
	CC_TRACE("client/close", rc < 0 ? -errno : rc);
	return got_data;
}

static void spawn_daemon(const char *socket)
{
	struct child_process daemon = CHILD_PROCESS_INIT;
	char buf[128];
	int r;

	strvec_pushl(&daemon.args,
		     "credential-cache--daemon", socket,
		     NULL);
	daemon.git_cmd = 1;
	daemon.no_stdin = 1;
	daemon.out = -1;

	if (start_command(&daemon))
		die_errno("unable to start cache daemon");
	CC_TRACE("client/spawn-pid", daemon.pid);
	r = read_in_full(daemon.out, buf, sizeof(buf));
	CC_TRACE("client/spawn-read", r < 0 ? -errno : r);
	if (r < 0)
		die_errno("unable to read result code from cache daemon");
	if (r != 3 || memcmp(buf, "ok\n", 3))
		die("cache daemon did not start: %.*s", r, buf);

	child_process_clear(&daemon);
	close(daemon.out);
}

static void do_cache(const char *socket, const char *action, int timeout,
		     int flags)
{
	struct strbuf buf = STRBUF_INIT;

	trace2_data_string("cc-debug", NULL, "client/action", action);
	trace2_data_string("cc-debug", NULL, "client/socket", socket);
	CC_TRACE("client/old", cc_old_client());
	CC_TRACE("client/no-wait", cc_no_wait());
	strbuf_addf(&buf, "action=%s\n", action);
	strbuf_addf(&buf, "timeout=%d\n", timeout);
	if (flags & FLAG_RELAY) {
		if (strbuf_read(&buf, 0, 0) < 0)
			die_errno("unable to relay credential");
	}
	/*
	 * End the request with an empty line, unless it already ends with
	 * one. The daemon stops reading there (see credential_read()), so
	 * it does not have to wait for the end of the connection, which
	 * Windows' AF_UNIX sockets can fail to report to a read that is
	 * already waiting.
	 */
	if (!cc_old_client()) {
		strbuf_complete_line(&buf);
		if (buf.buf[buf.len - 2] != '\n')
			strbuf_addch(&buf, '\n');
	}

	if (send_request(socket, &buf) < 0) {
		if (connection_fatally_broken(errno))
			die_errno("unable to connect to cache daemon");
		if (flags & FLAG_SPAWN) {
			spawn_daemon(socket);
			if (send_request(socket, &buf) < 0)
				die_errno("unable to connect to cache daemon");
		}
	}
	strbuf_release(&buf);
}

static char *get_socket_path(void)
{
	struct stat sb;
	char *old_dir, *socket;
	old_dir = interpolate_path("~/.git-credential-cache", 0);
	if (old_dir && !stat(old_dir, &sb) && S_ISDIR(sb.st_mode))
		socket = xstrfmt("%s/socket", old_dir);
	else
		socket = xdg_cache_home("credential/socket");
	free(old_dir);
	return socket;
}

static void announce_capabilities(void)
{
	struct credential c = CREDENTIAL_INIT;
	c.capa_authtype.request_initial = 1;
	credential_announce_capabilities(&c, stdout);
}

int cmd_credential_cache(int argc,
			 const char **argv,
			 const char *prefix,
			 struct repository *repo UNUSED)
{
	const char *socket_path_arg = NULL;
	char *socket_path;
	int timeout = 900;
	const char *op;
	const char * const usage[] = {
		"git credential-cache [<options>] <action>",
		NULL
	};
	struct option options[] = {
		OPT_INTEGER(0, "timeout", &timeout,
			    "number of seconds to cache credentials"),
		OPT_STRING(0, "socket", &socket_path_arg, "path",
			   "path of cache-daemon socket"),
		OPT_END()
	};

	argc = parse_options(argc, argv, prefix, options, usage, 0);
	if (!argc)
		usage_with_options(usage, options);
	op = argv[0];

	if (!have_unix_sockets())
		die(_("credential-cache unavailable; no unix socket support"));

	socket_path = xstrdup_or_null(socket_path_arg);
	if (!socket_path)
		socket_path = get_socket_path();
	if (!socket_path)
		die("unable to find a suitable socket path; use --socket");

	if (!strcmp(op, "exit"))
		do_cache(socket_path, op, timeout, 0);
	else if (!strcmp(op, "get") || !strcmp(op, "erase"))
		do_cache(socket_path, op, timeout, FLAG_RELAY);
	else if (!strcmp(op, "store"))
		do_cache(socket_path, op, timeout, FLAG_RELAY|FLAG_SPAWN);
	else if (!strcmp(op, "capability"))
		announce_capabilities();
	else
		; /* ignore unknown operation */

	free(socket_path);
	return 0;
}

#else

int cmd_credential_cache(int argc, const char **argv, const char *prefix,
			 struct repository *repo UNUSED)
{
	const char * const usage[] = {
		"git credential-cache [options] <action>",
		"",
		"credential-cache is disabled in this build of Git",
		NULL
	};
	struct option options[] = { OPT_END() };

	argc = parse_options(argc, argv, prefix, options, usage, 0);
	die(_("credential-cache unavailable; no unix socket support"));
}

#endif /* NO_UNIX_SOCKETS */
