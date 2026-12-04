/* fptest (2026-12-04, NebulaOS#41): floating-point consistency test for the
 * Ingenic X2000 (Nebula Pad). No device access, no motion, no heater.
 *
 * Why: the Datel OS project (open firmware for the Creality K1, the same
 * X2000) measured wrong double-precision results at the stock 1200 MHz CPU
 * clock, mostly with both hardware threads computing at once, and none at
 * 912 MHz in 1.7 million rounds (datel-os docs/DIAGNOSTICS.md, 2026-11-15).
 * The #41 freezes happen only while both hardware threads are busy.
 *
 *   fptest SECONDS [1|2]   one worker pinned to each CPU (or one on CPU1)
 *                          computes the same double-precision rounds and
 *                          compares every result bit for bit with a
 *                          reference; a line every 10 s and FP_RESULT at the
 *                          end. Exit 1 on any mismatch. Sound hardware gives
 *                          the same reference bits on every X2000.
 *
 * Build (Buildroot toolchain, as tools/hwcap/ddrchurn.c):
 *   mipsel-linux-gcc -Os -ffp-contract=off -fno-math-errno -s -pthread -no-pie
 *     -fno-asynchronous-unwind-tables -Wl,-z,noexecstack -Wl,-z,max-page-size=4096
 *     -o fptest fptest.c -lm
 * then gzip -9 -n | base64 = fptest.gz.b64.
 */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* ------------------------------------------------------------------ FP -- */

#define NVAL 8
#define SEED 1.25

static uint64_t reference[NVAL];
static volatile sig_atomic_t sig_seen;	/* SIGINT/TERM/HUP: stop and clean up */
static volatile int stop_workers;
static pthread_mutex_t out_lock = PTHREAD_MUTEX_INITIALIZER;
static int reference_shown;

/* One round: 4000 dependent steps of the operations Klipper's step
 * generation uses (multiply, add, divide, square root), including the step
 * time of a constant-acceleration move. Deterministic: on sound hardware
 * every round gives the same bits. */
static void fp_round(double seed, uint64_t out[NVAL])
{
	volatile double s = seed;	/* not a compile-time constant */
	double a = s, b = s * 0.5, c = 1.0 / s, d = s + 2.0;
	double e = 0.25, f = 3.0, g = s * s, h = 7.0 / s;
	int i;

	for (i = 1; i <= 4000; i++) {
		double x = (double)i;
		double v0 = 1.0 + a * 1e-3, acc = 3000.0 + x, dist = 0.0125 * x;
		double t = (sqrt(v0 * v0 + 2.0 * acc * dist) - v0) / acc;

		a = a * 1.0000001 + t * 1e-3 - b / (x + 1.0) * 1e-6;
		b = sqrt(b * b + e) - d * 1e-9;
		c = c + a * 1e-7 - f / (x + 3.0);
		d = d * 0.9999999 + g * 1e-6;
		e = e + 1.0 / (x * x + h);
		f = f - c * 1e-8 + t;
		g = g * 1.0000003 - ((t * x - 1.5) * x + 0.25) * 1e-12;
		h = h + sqrt(x) * 1e-6 - e * 1e-14;
	}
	{
		double v[NVAL] = { a, b, c, d, e, f, g, h };
		memcpy(out, v, sizeof(v));
	}
}

struct worker {
	int cpu;
	int pinned;
	pthread_t th;
	unsigned long rounds;
	unsigned long errors;
};

static void *worker_main(void *arg)
{
	struct worker *w = arg;
	cpu_set_t set;
	uint64_t got[NVAL];

	CPU_ZERO(&set);
	CPU_SET(w->cpu, &set);
	w->pinned = sched_setaffinity(0, sizeof(set), &set) == 0;
	while (!stop_workers) {
		fp_round(SEED, got);
		__atomic_add_fetch(&w->rounds, 1, __ATOMIC_RELAXED);
		if (memcmp(got, reference, sizeof(got)) != 0) {
			unsigned long n = __atomic_add_fetch(&w->errors, 1, __ATOMIC_RELAXED);
			if (n <= 3) {
				int k;
				pthread_mutex_lock(&out_lock);
				printf("fp: MISMATCH cpu%d round %lu:", w->cpu, w->rounds);
				for (k = 0; k < NVAL; k++)
					if (got[k] != reference[k])
						printf(" v%d=%016llx(ref %016llx)", k,
						       (unsigned long long)got[k],
						       (unsigned long long)reference[k]);
				printf("\n");
				pthread_mutex_unlock(&out_lock);
			}
		}
	}
	return NULL;
}

static void on_signal(int sig)
{
	(void)sig;
	sig_seen = 1;
}

static int make_reference(void)
{
	uint64_t r[3][NVAL];
	int i;

	for (i = 0; i < 3; i++)
		fp_round(SEED, r[i]);
	if (!memcmp(r[0], r[1], sizeof(r[0])) || !memcmp(r[0], r[2], sizeof(r[0]))) {
		memcpy(reference, r[0], sizeof(reference));
		return 0;
	}
	if (!memcmp(r[1], r[2], sizeof(r[1]))) {
		memcpy(reference, r[1], sizeof(reference));
		return 0;
	}
	return -1;
}

/* -> number of mismatches; *rounds_out = rounds done */
static long run_fp(unsigned seconds, int nthreads, const char *label, unsigned long *rounds_out)
{
	struct worker w[2];
	unsigned long t, rounds, errors;
	int i;

	if (make_reference()) {
		printf("fp: REFERENCE_UNSTABLE (three reference rounds disagree)\n");
		return -1;
	}
	if (!reference_shown) {
		reference_shown = 1;
		printf("fp: reference");
		for (i = 0; i < NVAL; i++)
			printf(" %016llx", (unsigned long long)reference[i]);
		printf("\n");
	}
	memset(w, 0, sizeof(w));
	stop_workers = 0;
	for (i = 0; i < nthreads; i++) {
		w[i].cpu = nthreads == 1 ? 1 : i;
		if (pthread_create(&w[i].th, NULL, worker_main, &w[i])) {
			printf("fp: thread start failed\n");
			stop_workers = 1;
			nthreads = i;
			break;
		}
	}
	for (t = 0; t < seconds && !sig_seen; t++) {
		sleep(1);
		if ((t + 1) % 10 == 0) {
			pthread_mutex_lock(&out_lock);
			printf("fp: %s t=%lus", label, t + 1);
			for (i = 0; i < nthreads; i++)
				printf(" cpu%d=%lu/%lu", w[i].cpu,
				       __atomic_load_n(&w[i].rounds, __ATOMIC_RELAXED),
				       __atomic_load_n(&w[i].errors, __ATOMIC_RELAXED));
			printf("\n");
			pthread_mutex_unlock(&out_lock);
		}
	}
	stop_workers = 1;
	rounds = errors = 0;
	for (i = 0; i < nthreads; i++) {
		pthread_join(w[i].th, NULL);
		rounds += w[i].rounds;
		errors += w[i].errors;
		if (!w[i].pinned)
			printf("fp: worker for cpu%d could not be pinned\n", w[i].cpu);
	}
	*rounds_out = rounds;
	return (long)errors;
}

/* ---------------------------------------------------------------- main -- */

int main(int argc, char **argv)
{
	struct sigaction sa;
	unsigned long rounds = 0;
	int threads = argc == 3 ? atoi(argv[2]) : 2;
	long errors;

	setvbuf(stdout, NULL, _IOLBF, 0);
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);
	if ((argc != 2 && argc != 3) || (threads != 1 && threads != 2)) {
		printf("usage: fptest SECONDS [1|2]\n");
		return 2;
	}
	errors = run_fp((unsigned)atoi(argv[1]), threads, "run", &rounds);
	if (errors < 0)
		return 1;
	printf("FP_RESULT threads=%d rounds=%lu errors=%ld\n", threads, rounds, errors);
	return errors ? 1 : 0;
}
