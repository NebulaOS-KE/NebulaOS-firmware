/* storestarve (2026-12-05, NebulaOS#41): can one X2000 hardware thread's
 * write be held back while both threads spin in tight read loops?
 * No device access, no motion, no heater; user space only, interrupts stay
 * on, so nothing here can hang the printer.
 *
 * Why: the #41 freezes stop both hardware threads at once, with no kernel
 * message, at 1200 and at 912 MHz. The two threads share one L1 data cache.
 * Our 6.6 kernel's spinlocks release with a plain store and wait in tight
 * load loops (queued spinlocks, cpu_relax() = barrier()); Creality's stock
 * 4.4 kernel ends every unlock with a sync (nudge_writes). Loongson-3 is a
 * MIPS core known to hold a store back indefinitely during a tight read
 * loop (upstream cpu_relax() = smp_mb() there). If the X2000 does the same,
 * two threads that each store and then spin can wait for each other until
 * an interrupt breaks the loop - in the kernel, with interrupts off, never.
 *
 *   storestarve SECONDS   thread A on CPU0, thread B on CPU1 (SCHED_FIFO 1
 *                         when allowed) hand a counter back and forth:
 *                         A stores ping and spins until pong matches, B
 *                         spins until ping changes and stores pong. Four
 *                         variants, rotated in 5 s slices (1 s pause each):
 *                           split      ping/pong in different cache lines
 *                           sameline   both in one 32-byte line
 *                           syncstore  split + sync after each store
 *                                      (stock 4.4's unlock)
 *                           syncloop   split + sync in each spin iteration
 *                                      (cpu_relax() = smp_mb())
 *                         Per variant: round trips, time histogram (A's
 *                         clock around store+spin), longest round trip.
 *                         Interrupts and preemption hit every variant alike;
 *                         long round trips only in the plain variants =
 *                         writes held back by the read loops.
 *
 * Build (Buildroot toolchain, as tools/hwcap/fptest.c):
 *   mipsel-linux-gcc -O2 -s -pthread -no-pie -fno-asynchronous-unwind-tables
 *     -Wl,-z,noexecstack -Wl,-z,max-page-size=4096 -o storestarve storestarve.c
 * then gzip -9 -n | base64 = storestarve.gz.b64.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#define NVAR 4
#define STOP 0xffffffffu
#define NBUCKET 16

static const char *const var_name[NVAR] = { "split", "sameline", "syncstore", "syncloop" };
/* upper bounds of the histogram buckets in ns; the last is open */
static const uint32_t bucket_ns[NBUCKET - 1] = {
	1000, 2000, 5000, 10000, 20000, 50000, 100000, 200000, 500000,
	1000000, 2000000, 5000000, 10000000, 20000000, 50000000 };

struct line { volatile uint32_t v; uint32_t pad[31]; } __attribute__((aligned(128)));
static struct line l_ping, l_pong;			/* split: own 128-byte lines */
static struct { volatile uint32_t ping, pong; } __attribute__((aligned(128))) same;

static volatile int variant;
static volatile sig_atomic_t sig_seen;
static pthread_barrier_t bar;

struct stats {
	uint64_t rounds, ns_total, ns_max;
	uint64_t hist[NBUCKET];
	long nivcsw_a, nivcsw_b;
};
static struct stats st[NVAR];

#define SYNC() __asm__ __volatile__("sync" ::: "memory")

static inline volatile uint32_t *pingp(int v) { return v == 1 ? &same.ping : &l_ping.v; }
static inline volatile uint32_t *pongp(int v) { return v == 1 ? &same.pong : &l_pong.v; }

static uint64_t now_ns(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000u + t.tv_nsec;
}

static void pin(int cpu)
{
	cpu_set_t s;
	struct sched_param p = { .sched_priority = 1 };

	CPU_ZERO(&s);
	CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof(s), &s)) {
		fprintf(stderr, "storestarve: cannot pin to CPU%d\n", cpu);
		exit(3);
	}
	if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &p))
		setpriority(PRIO_PROCESS, 0, -20);	/* best effort */
}

static long nivcsw(void)
{
	struct rusage r;

	getrusage(RUSAGE_THREAD, &r);
	return r.ru_nivcsw;
}

/* B: wait for each new ping, answer with pong. Ends a slice on STOP. */
static void *thread_b(void *arg)
{
	(void)arg;
	pin(1);
	for (;;) {
		int v;
		uint32_t last = 0;
		volatile uint32_t *pi, *po;
		long c0;

		pthread_barrier_wait(&bar);		/* slice start */
		v = variant;
		if (v < 0)
			break;
		pi = pingp(v);
		po = pongp(v);
		c0 = nivcsw();
		for (;;) {
			uint32_t x;

			if (v == 3) {
				while ((x = *pi) == last)
					SYNC();
			} else {
				while ((x = *pi) == last)
					;
			}
			if (x == STOP)
				break;
			last = x;
			*po = x;
			if (v == 2)
				SYNC();
		}
		st[v].nivcsw_b += nivcsw() - c0;
		pthread_barrier_wait(&bar);		/* slice end */
	}
	return NULL;
}

static void slice(int v, uint64_t ns)
{
	volatile uint32_t *pi = pingp(v), *po = pongp(v);
	struct stats *s = &st[v];
	uint64_t end, t0, t1, d;
	uint32_t i = 0;
	long c0;
	int b;

	*pi = 0;
	*po = 0;
	SYNC();
	variant = v;
	pthread_barrier_wait(&bar);
	c0 = nivcsw();
	end = now_ns() + ns;
	do {
		if (++i == STOP)
			i = 1;
		t0 = now_ns();
		*pi = i;
		if (v == 2)
			SYNC();
		if (v == 3) {
			while (*po != i)
				SYNC();
		} else {
			while (*po != i)
				;
		}
		t1 = now_ns();
		d = t1 - t0;
		s->rounds++;
		s->ns_total += d;
		if (d > s->ns_max)
			s->ns_max = d;
		for (b = 0; b < NBUCKET - 1 && d >= bucket_ns[b]; b++)
			;
		s->hist[b]++;
	} while (t1 < end && !sig_seen);
	*pi = STOP;
	SYNC();
	s->nivcsw_a += nivcsw() - c0;
	pthread_barrier_wait(&bar);
}

static void report(const char *tag)
{
	int v, b;

	for (v = 0; v < NVAR; v++) {
		struct stats *s = &st[v];

		printf("%s %-9s rounds=%llu avg_ns=%llu max_us=%llu preempt_a=%ld preempt_b=%ld hist",
		       tag, var_name[v], (unsigned long long)s->rounds,
		       (unsigned long long)(s->rounds ? s->ns_total / s->rounds : 0),
		       (unsigned long long)(s->ns_max / 1000), s->nivcsw_a, s->nivcsw_b);
		for (b = 0; b < NBUCKET; b++) {
			if (!s->hist[b])
				continue;
			if (b < NBUCKET - 1)
				printf(" <%uus:%llu", bucket_ns[b] / 1000, (unsigned long long)s->hist[b]);
			else
				printf(" >=%uus:%llu", bucket_ns[NBUCKET - 2] / 1000, (unsigned long long)s->hist[b]);
		}
		printf("\n");
	}
	fflush(stdout);
}

static void on_signal(int sig)
{
	(void)sig;
	sig_seen = 1;
}

int main(int argc, char **argv)
{
	int secs = argc > 1 ? atoi(argv[1]) : 240;
	uint64_t start, next_report;
	pthread_t tb;
	int v = 0, slices = 0;

	if (secs < 8 || secs > 7200) {
		fprintf(stderr, "usage: storestarve SECONDS (8..7200)\n");
		return 2;
	}
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	signal(SIGHUP, on_signal);
	setvbuf(stdout, NULL, _IOLBF, 0);
	pthread_barrier_init(&bar, NULL, 2);
	pin(0);
	if (pthread_create(&tb, NULL, thread_b, NULL)) {
		fprintf(stderr, "storestarve: cannot start thread B\n");
		return 3;
	}
	{
		int pol;
		struct sched_param p;

		pthread_getschedparam(pthread_self(), &pol, &p);
		printf("storestarve: seconds=%d policy=%s variants split,sameline,syncstore,syncloop in 5 s slices\n",
		       secs, pol == SCHED_FIFO ? "fifo1" : "other");
	}
	start = now_ns();
	next_report = start + 60ull * 1000000000u;
	while (!sig_seen && now_ns() - start < (uint64_t)secs * 1000000000u) {
		slice(v, 5ull * 1000000000u);
		slices++;
		v = (v + 1) % NVAR;
		usleep(1000000);			/* let the rest of the system run */
		if (now_ns() >= next_report) {
			report("storestarve: so-far");
			next_report += 60ull * 1000000000u;
		}
	}
	variant = -1;
	pthread_barrier_wait(&bar);
	pthread_join(tb, NULL);
	report("storestarve: final");
	{
		uint64_t plain = st[0].ns_max > st[1].ns_max ? st[0].ns_max : st[1].ns_max;
		uint64_t synced = st[2].ns_max > st[3].ns_max ? st[2].ns_max : st[3].ns_max;

		printf("STORESTARVE_RESULT slices=%d plain_max_us=%llu sync_max_us=%llu\n", slices,
		       (unsigned long long)(plain / 1000), (unsigned long long)(synced / 1000));
	}
	return sig_seen ? 130 : 0;
}
