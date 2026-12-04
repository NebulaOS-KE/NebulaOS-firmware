/* cpuclk (2026-12-04, NebulaOS#41): CPU clock tool for the Ingenic X2000
 * (Nebula Pad). Touches only the clock registers (CPM); no motion, no heater.
 *
 *   cpuclk          the clock registers and rates (read only)
 *   cpuclk MHZ      CPU clock to MHZ (768..1200, a multiple of 24): CPU and L2
 *                   are parked on MPLL/2 (750/375 MHz) while the APLL is
 *                   reprogrammed, then moved back. Until the next boot.
 *                   Refuses (exit 3, nothing written) unless CPU and L2 are
 *                   the APLL's only users and the clocks are the Nebula Pad
 *                   boot loader's; exit 5 = failed after writing (state is
 *                   printed; every intermediate state runs the CPU from a
 *                   running PLL, and a re-run resumes from the parked state).
 *
 * Sequence: X2000 programming manual 19.1.2.1/.2/.34 (CPCCR CE_CPU and the
 * glitch-free muxes, CPCSR CDIV_BUSY/CPU_MUX, CPAPCR PLLEN low before a
 * change, PLL_ON), in the order Datel OS proved on the K1's identical clock
 * tree (k1-linux drivers/clk/ingenic/x2000-cgu.c, tools/fptest/cpuclk.c):
 * dividers first then the mux when parking, the mux first then the dividers
 * when returning.
 *
 * CPUCLK_MEM=<file> uses a 4 KiB file instead of /dev/mem (tests): every
 * register write is printed and status polls succeed at once.
 *
 * Build (Buildroot toolchain, as tools/hwcap/ddrchurn.c):
 *   mipsel-linux-gcc -Os -s -no-pie -fno-asynchronous-unwind-tables
 *     -Wl,-z,noexecstack -Wl,-z,max-page-size=4096 -o cpuclk cpuclk.c
 * then gzip -9 -n | base64 = cpuclk.gz.b64.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

/* --------------------------------------------------------------- clock -- */

#define CPM_PHYS	0x10000000u
#define R_CPCCR		0x00
#define R_CPAPCR	0x10
#define R_CPMPCR	0x14
#define R_DDRCDR	0x2c
#define R_CPCSR		0xd4

#define CCR_CE_CPU	(1u << 22)
#define CSR_CDIV_BUSY	(1u << 0)
#define CSR_DIV_BUSY	(7u << 0)
#define CSR_CPU_MUX	(1u << 30)
#define PLL_ON		(1u << 3)
#define PLL_LOCK	(1u << 2)
#define PLL_EN		(1u << 0)
/* everything in CPAPCR but the feedback divider: reference divider 0,
 * output divider code 1 (/2), filter range 3 (18-30 MHz), enabled - the
 * Nebula Pad boot loader's APLL setting (0x0310086d at 1200 MHz) */
#define APLL_FIXED	0x00000861u
#define APLL_FIXED_MASK	(~((0x1ffu << 20) | PLL_ON | PLL_LOCK))

static volatile uint32_t *cpm;
static int fake;

static uint32_t rd(unsigned off)
{
	return cpm[off / 4];
}

static void wr(unsigned off, uint32_t v)
{
	if (fake)
		printf("clock: write 0x%02x = 0x%08x\n", off, v);
	cpm[off / 4] = v;
	__sync_synchronize();
}

static double now_s(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static int wait_bits(unsigned off, uint32_t mask, uint32_t want, double max_s)
{
	double t0 = now_s();
	int i;

	if (fake)
		return 0;
	/* let a just-started mux switch or divider change show in the status
	 * bits before trusting them (100 uncached reads, ~10-20 us) */
	for (i = 0; i < 100; i++)
		(void)rd(off);
	while ((rd(off) & mask) != want)
		if (now_s() - t0 > max_s)
			return -1;
	return 0;
}

static int map_cpm(int quiet)
{
	const char *path = getenv("CPUCLK_MEM");
	int fd;
	void *p;

	fake = path && *path;
	fd = open(fake ? path : "/dev/mem", O_RDWR | (fake ? 0 : O_SYNC));
	if (fd < 0) {
		if (!quiet)
			printf("clock: cannot open %s\n", fake ? path : "/dev/mem");
		return -1;
	}
	p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, fake ? 0 : CPM_PHYS);
	close(fd);
	if (p == MAP_FAILED) {
		if (!quiet)
			printf("clock: cannot map the clock registers\n");
		return -1;
	}
	cpm = p;
	return 0;
}

/* PLL output in MHz: 24 MHz * 2 * (FD + 1) / (RD + 1) / OD (0 if off) */
static unsigned pll_mhz(uint32_t v)
{
	static const unsigned char odiv[8] = { 0, 2, 4, 8, 16, 32, 64, 0 };
	unsigned fd = (v >> 20) & 0x1ff, rdv = (v >> 14) & 0x3f, od = (v >> 11) & 7;

	if (!(v & PLL_EN) || !odiv[od])
		return 0;
	return 48u * (fd + 1) / (rdv + 1) / odiv[od];
}

/* CPU clock in MHz from CPCCR (0 if stopped or unknown); *l2 the L2 clock */
static unsigned cpu_mhz(uint32_t ccr, unsigned *l2)
{
	unsigned src = ccr >> 30, cpll = (ccr >> 28) & 3, in = 0;

	if (cpll == 1)
		in = src == 2 ? pll_mhz(rd(R_CPAPCR)) : src == 1 ? 24 : 0;
	else if (cpll == 2)
		in = pll_mhz(rd(R_CPMPCR));
	if (l2)
		*l2 = in / (((ccr >> 4) & 0xf) + 1);
	return in / ((ccr & 0xf) + 1);
}

/* Peripheral clocks whose mux can pick SCLK_A (= the APLL): value 0. The
 * Ingenic boot loader puts them all on MPLL/EPLL; one on SCLK_A would change
 * speed with the CPU clock, so the tool refuses then. */
static const struct {
	const char *name;
	unsigned off;
	int onebit;	/* I2S: bit 30 only, 0 SCLK_A / 1 EPLL */
} periph[] = {
	{ "lcd", 0x64, 0 }, { "msc0", 0x68, 0 }, { "msc1", 0xa4, 0 }, { "msc2", 0xa8, 0 },
	{ "sfc", 0x74, 0 }, { "ssi", 0x5c, 0 }, { "cim", 0x78, 0 }, { "pwm", 0x6c, 0 },
	{ "isp", 0x30, 0 }, { "rsa", 0x50, 0 }, { "mac", 0x54, 0 }, { "mactx", 0x58, 0 },
	{ "mactx1", 0xdc, 0 }, { "macptp", 0x4c, 0 }, { "i2s0", 0x60, 1 }, { "i2s1", 0x7c, 1 },
	{ "i2s2", 0x84, 1 }, { "i2s3", 0x8c, 1 },
};

static const char *periph_src(unsigned i)
{
	uint32_t v = rd(periph[i].off);

	if (periph[i].onebit)
		return (v >> 30) & 1 ? "epll" : "sclka";
	switch (v >> 30) {
	case 0: return "sclka";
	case 1: return "mpll";
	case 2: return "epll/ext";
	default: return "?";
	}
}

static void print_clock(const char *tag)
{
	uint32_t ccr = rd(R_CPCCR);
	unsigned l2, cpu = cpu_mhz(ccr, &l2), i;

	printf("clock: %s CPCCR=0x%08x CPAPCR=0x%08x CPMPCR=0x%08x CPCSR=0x%08x DDRCDR=0x%08x\n",
	       tag, ccr, rd(R_CPAPCR), rd(R_CPMPCR), rd(R_CPCSR), rd(R_DDRCDR));
	printf("clock: %s apll=%u mpll=%u cpu=%u l2=%u MHz cpu_source=%s\n", tag,
	       pll_mhz(rd(R_CPAPCR)), pll_mhz(rd(R_CPMPCR)), cpu, l2,
	       ((ccr >> 28) & 3) == 1 ? "apll" : ((ccr >> 28) & 3) == 2 ? "mpll" : "?");
	printf("clock: %s peripherals", tag);
	for (i = 0; i < sizeof(periph) / sizeof(periph[0]); i++)
		printf(" %s=%s", periph[i].name, periph_src(i));
	printf("\nCPU_MHZ=%u\n", cpu);
}

/* 0 ok, 3 refused (nothing written), 5 failed after writing (state printed) */
static int set_clock(unsigned mhz)
{
	uint32_t ccr = rd(R_CPCCR), apcr = rd(R_CPAPCR), csr = rd(R_CPCSR);
	unsigned cpll = (ccr >> 28) & 3, cdiv = ccr & 0xf, l2div = (ccr >> 4) & 0xf;
	int parked, normal, ret = 0;
	unsigned i;
	uint32_t v, newp;
	sigset_t all, old;

	/* the APLL keeps its output divider /2, so its VCO runs at twice MHZ;
	 * 768 MHz (VCO 1536) is the lowest step allowed, near Datel's 816 */
	if (mhz < 768 || mhz > 1200 || mhz % 24) {
		printf("clock: REFUSED %u MHz: 768..1200 in steps of 24 only\n", mhz);
		return 3;
	}
	if ((ccr >> 30) != 2 || ((ccr >> 26) & 3) == 1 || ((ccr >> 24) & 3) == 1) {
		printf("clock: REFUSED: SCLK_A is not the APLL, or an AHB bus runs from it (CPCCR=0x%08x)\n", ccr);
		return 3;
	}
	if (((rd(R_DDRCDR) >> 30) & 3) == 1) {
		printf("clock: REFUSED: the DDR runs from SCLK_A\n");
		return 3;
	}
	if (pll_mhz(rd(R_CPMPCR)) != 1500) {
		printf("clock: REFUSED: MPLL is not 1500 MHz (CPMPCR=0x%08x)\n", rd(R_CPMPCR));
		return 3;
	}
	for (i = 0; i < sizeof(periph) / sizeof(periph[0]); i++)
		if (!strcmp(periph_src(i), "sclka")) {
			printf("clock: REFUSED: peripheral clock %s runs from SCLK_A\n", periph[i].name);
			return 3;
		}
	normal = cpll == 1 && cdiv == 0 && l2div == 1;
	parked = cpll == 2 && cdiv == 1 && l2div == 3;
	if (!normal && !parked) {
		printf("clock: REFUSED: CPU mux/dividers not as expected (CPCCR=0x%08x)\n", ccr);
		return 3;
	}
	if (csr & CSR_DIV_BUSY || !(csr & CSR_CPU_MUX)) {
		printf("clock: REFUSED: a clock change is in progress (CPCSR=0x%08x)\n", csr);
		return 3;
	}
	if (normal && (apcr & APLL_FIXED_MASK) != APLL_FIXED) {
		printf("clock: REFUSED: APLL setting not the boot loader's (CPAPCR=0x%08x)\n", apcr);
		return 3;
	}
	if (normal && pll_mhz(apcr) == mhz) {
		printf("clock: already %u MHz\n", mhz);
		return 0;
	}

	/* no interruption between the steps; SIGKILL can still stop us, and every
	 * state in between runs the CPU from a running PLL */
	sigfillset(&all);
	sigprocmask(SIG_BLOCK, &all, &old);

	/* 1. park: CPU /2 and L2 /4 under CE_CPU (APLL: 600 and 300 MHz), then
	 *    CPU and L2 to MPLL (750 and 375 MHz) */
	if (normal) {
		v = (ccr & ~0xffu & ~((1u << 21) | (1u << 20))) | 0x31u;
		wr(R_CPCCR, v | CCR_CE_CPU);
		if (wait_bits(R_CPCSR, CSR_CDIV_BUSY, 0, 0.1)) {
			wr(R_CPCCR, v);
			printf("clock: FAILED: divider change did not finish (park)\n");
			ret = 5;
			goto out;
		}
		wr(R_CPCCR, v);
		v = (v & ~(3u << 28)) | (2u << 28);
		wr(R_CPCCR, v);
		if (wait_bits(R_CPCSR, CSR_CPU_MUX, CSR_CPU_MUX, 0.1)) {
			printf("clock: FAILED: CPU mux did not settle on MPLL\n");
			ret = 5;
			goto out;
		}
		ccr = v;
	}

	/* 2. APLL off, new feedback divider, on; wait until it is stable */
	newp = ((uint32_t)(mhz / 24 - 1) << 20) | APLL_FIXED;
	wr(R_CPAPCR, 0);
	wr(R_CPAPCR, newp);
	if (wait_bits(R_CPAPCR, PLL_ON, PLL_ON, 0.02)) {
		uint32_t back = (apcr & ~(PLL_ON | PLL_LOCK)) | PLL_EN;

		if ((apcr & APLL_FIXED_MASK) != APLL_FIXED)
			back = (49u << 20) | APLL_FIXED;	/* 1200 MHz */
		wr(R_CPAPCR, 0);
		wr(R_CPAPCR, back);
		if (wait_bits(R_CPAPCR, PLL_ON, PLL_ON, 0.02)) {
			printf("clock: FAILED: the APLL does not lock; CPU stays on MPLL (750 MHz)\n");
			ret = 5;
			goto out;
		}
		printf("clock: FAILED: the APLL did not lock at %u MHz; previous setting restored\n", mhz);
		ret = 5;
	}

	/* 3. CPU and L2 back to SCLK_A (still /2 and /4), then /1 and /2 under CE */
	v = (ccr & ~(3u << 28)) | (1u << 28);
	wr(R_CPCCR, v);
	if (wait_bits(R_CPCSR, CSR_CPU_MUX, CSR_CPU_MUX, 0.1)) {
		printf("clock: FAILED: CPU mux did not settle on SCLK_A\n");
		ret = 5;
		goto out;
	}
	v = (v & ~0xffu) | 0x10u;
	wr(R_CPCCR, v | CCR_CE_CPU);
	if (wait_bits(R_CPCSR, CSR_CDIV_BUSY, 0, 0.1)) {
		printf("clock: FAILED: divider change did not finish (return)\n");
		ret = 5;
	}
	wr(R_CPCCR, v);
out:
	sigprocmask(SIG_SETMASK, &old, NULL);
	if (!ret && !fake && cpu_mhz(rd(R_CPCCR), NULL) != mhz) {
		printf("clock: FAILED: CPU clock reads %u MHz after the change\n",
		       cpu_mhz(rd(R_CPCCR), NULL));
		ret = 5;
	}
	if (!ret)
		printf("clock: CPU set to %u MHz\n", mhz);
	print_clock(ret ? "after-failure" : "now");
	return ret;
}

/* ---------------------------------------------------------------- main -- */

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc > 2) {
		printf("usage: cpuclk [MHZ]\n");
		return 2;
	}
	if (map_cpm(0))
		return 4;
	if (argc == 1) {
		print_clock("state");
		return 0;
	}
	return set_clock((unsigned)atoi(argv[1]));
}
