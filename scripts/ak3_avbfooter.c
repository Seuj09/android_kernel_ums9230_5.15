/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * ak3_avbfooter - Zero-dependency streaming AOSP AVB 1.3 hash footer stamper
 * and verifier for AnyKernel3 on Infinix Smart 8 (X6525 / UMS9230).
 *
 * Appends an unsigned SHA-256 AVB0 VBMeta block (algo=0) + 64-byte AVBf footer
 * at (partition_size - 64), matching AOSP/Lunaris/OrangeFox images so unlocked
 * Transsion/Unisoc LK (spd_dump flags=1) accepts repacked boot/vendor_boot/dtbo
 * images without modifying vbmeta.
 *
 * Usage: ak3_avbfooter <image_path> <part_name> <partition_size_bytes>
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

/* ---- Minimal FIPS 180-4 SHA-256 ---- */
struct sha256_ctx {
	uint32_t state[8];
	uint64_t bitlen;
	uint8_t data[64];
	size_t datalen;
};

static const uint32_t k256[64] = {
	0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
	0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
	0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
	0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
	0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
	0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
	0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
	0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

static inline uint32_t rotr32(uint32_t x, unsigned int n)
{
	return (x >> n) | (x << (32 - n));
}

static void sha256_transform(struct sha256_ctx *ctx, const uint8_t d[64])
{
	uint32_t m[64], a, b, c, dd, e, f, g, h, t1, t2;
	int i;

	for (i = 0; i < 16; i++)
		m[i] = ((uint32_t)d[i*4] << 24) | ((uint32_t)d[i*4+1] << 16) |
		       ((uint32_t)d[i*4+2] << 8) | (uint32_t)d[i*4+3];
	for (; i < 64; i++) {
		uint32_t s0 = rotr32(m[i-15], 7) ^ rotr32(m[i-15], 18) ^ (m[i-15] >> 3);
		uint32_t s1 = rotr32(m[i-2], 17) ^ rotr32(m[i-2], 19) ^ (m[i-2] >> 10);
		m[i] = m[i-16] + s0 + m[i-7] + s1;
	}
	a = ctx->state[0]; b = ctx->state[1]; c = ctx->state[2]; dd = ctx->state[3];
	e = ctx->state[4]; f = ctx->state[5]; g = ctx->state[6]; h = ctx->state[7];
	for (i = 0; i < 64; i++) {
		uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
		uint32_t ch = (e & f) ^ ((~e) & g);
		t1 = h + S1 + ch + k256[i] + m[i];
		uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
		uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
		t2 = S0 + maj;
		h = g; g = f; f = e; e = dd + t1;
		dd = c; c = b; b = a; a = t1 + t2;
	}
	ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += dd;
	ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(struct sha256_ctx *ctx)
{
	ctx->datalen = 0;
	ctx->bitlen = 0;
	ctx->state[0] = 0x6a09e667; ctx->state[1] = 0xbb67ae85;
	ctx->state[2] = 0x3c6ef372; ctx->state[3] = 0xa54ff53a;
	ctx->state[4] = 0x510e527f; ctx->state[5] = 0x9b05688c;
	ctx->state[6] = 0x1f83d9ab; ctx->state[7] = 0x5be0cd19;
}

static void sha256_update(struct sha256_ctx *ctx, const uint8_t *buf, size_t len)
{
	size_t i;

	for (i = 0; i < len; i++) {
		ctx->data[ctx->datalen++] = buf[i];
		if (ctx->datalen == 64) {
			sha256_transform(ctx, ctx->data);
			ctx->bitlen += 512;
			ctx->datalen = 0;
		}
	}
}

static void sha256_final(struct sha256_ctx *ctx, uint8_t out[32])
{
	size_t i = ctx->datalen;

	ctx->bitlen += ctx->datalen * 8;
	ctx->data[i++] = 0x80;
	if (i > 56) {
		while (i < 64)
			ctx->data[i++] = 0;
		sha256_transform(ctx, ctx->data);
		i = 0;
	}
	while (i < 56)
		ctx->data[i++] = 0;
	for (i = 0; i < 8; i++)
		ctx->data[63 - i] = (uint8_t)(ctx->bitlen >> (i * 8));
	sha256_transform(ctx, ctx->data);
	for (i = 0; i < 8; i++) {
		out[i*4]     = (uint8_t)(ctx->state[i] >> 24);
		out[i*4 + 1] = (uint8_t)(ctx->state[i] >> 16);
		out[i*4 + 2] = (uint8_t)(ctx->state[i] >> 8);
		out[i*4 + 3] = (uint8_t)(ctx->state[i]);
	}
}

static void put_be32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16);
	p[2] = (uint8_t)(v >> 8);  p[3] = (uint8_t)v;
}

static void put_be64(uint8_t *p, uint64_t v)
{
	put_be32(p, (uint32_t)(v >> 32));
	put_be32(p + 4, (uint32_t)v);
}

static uint64_t get_be64(const uint8_t *p)
{
	return ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48) |
	       ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32) |
	       ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16) |
	       ((uint64_t)p[6] << 8)  | (uint64_t)p[7];
}

static int hash_file_range(FILE *fp, const uint8_t salt[32], uint64_t len, uint8_t out[32])
{
	static uint8_t buf[65536];
	struct sha256_ctx ctx;
	uint64_t rem = len;

	if (fseeko(fp, 0, SEEK_SET) != 0)
		return -1;
	sha256_init(&ctx);
	sha256_update(&ctx, salt, 32);
	while (rem > 0) {
		size_t want = rem > sizeof(buf) ? sizeof(buf) : (size_t)rem;
		size_t got = fread(buf, 1, want, fp);
		if (got != want)
			return -1;
		sha256_update(&ctx, buf, got);
		rem -= got;
	}
	sha256_final(&ctx, out);
	return 0;
}

int main(int argc, char **argv)
{
	const char *path, *part_name;
	uint64_t part_sz, orig_sz, vbm_off, vbm_sz, gap;
	struct stat st;
	FILE *fp;
	uint8_t salt[32], digest[32], vdigest[32];
	struct sha256_ctx sctx;
	char salt_seed[128];
	uint8_t vbm[1024], ftr[64], rftr[64];
	static uint8_t zeros[65536];
	size_t plen, desc_payload, desc_total, aux_sz;
	uint8_t *d;

	if (argc != 4) {
		fprintf(stderr, "Usage: %s <image_path> <part_name> <partition_size>\n", argv[0]);
		return 2;
	}
	path = argv[1];
	part_name = argv[2];
	part_sz = strtoull(argv[3], NULL, 0);
	plen = strlen(part_name);
	if (plen == 0 || plen > 64 || part_sz < 65536) {
		fprintf(stderr, "ak3_avbfooter: invalid args (part=%s, size=%llu)\n",
			part_name, (unsigned long long)part_sz);
		return 2;
	}

	if (stat(path, &st) != 0) {
		perror("ak3_avbfooter: stat");
		return 1;
	}
	orig_sz = (uint64_t)st.st_size;
	vbm_off = (orig_sz + 4095ULL) & ~4095ULL;

	/* Deterministic 32-byte salt */
	snprintf(salt_seed, sizeof(salt_seed), "x6525-5.15-%s", part_name);
	sha256_init(&sctx);
	sha256_update(&sctx, (const uint8_t *)salt_seed, strlen(salt_seed));
	sha256_final(&sctx, salt);

	fp = fopen(path, "r+b");
	if (!fp) {
		perror("ak3_avbfooter: fopen");
		return 1;
	}

	if (hash_file_range(fp, salt, orig_sz, digest) != 0) {
		fprintf(stderr, "ak3_avbfooter: failed hashing %s\n", path);
		fclose(fp);
		return 1;
	}

	/* Build AvbHashDescriptor (tag=2) */
	desc_payload = 8 + 32 + 16 + 60 + plen + 32 + 32;
	desc_payload = (desc_payload + 7) & ~(size_t)7;
	desc_total = 16 + desc_payload;
	aux_sz = (desc_total + 63) & ~(size_t)63;
	vbm_sz = 256 + aux_sz;

	if (vbm_sz > sizeof(vbm) || vbm_off + vbm_sz + 64 > part_sz) {
		fprintf(stderr, "ak3_avbfooter: image (%llu) + vbmeta exceeds partition (%llu)\n",
			(unsigned long long)orig_sz, (unsigned long long)part_sz);
		fclose(fp);
		return 1;
	}

	memset(vbm, 0, sizeof(vbm));
	memcpy(vbm, "AVB0", 4);
	put_be32(vbm + 4, 1);              /* required_libavb_version_major = 1 */
	put_be32(vbm + 8, 0);              /* required_libavb_version_minor = 0 */
	put_be64(vbm + 12, 0);             /* authentication_data_block_size = 0 */
	put_be64(vbm + 20, aux_sz);        /* auxiliary_data_block_size */
	put_be32(vbm + 28, 0);             /* algorithm_type = 0 (NONE) */
	put_be64(vbm + 96, 0);             /* descriptors_offset = 0 */
	put_be64(vbm + 104, desc_total);   /* descriptors_size */
	memcpy(vbm + 128, "avbtool 1.3.0", 13);

	d = vbm + 256;
	put_be64(d, 2);                    /* AVB_DESCRIPTOR_TAG_HASH = 2 */
	put_be64(d + 8, desc_payload);
	put_be64(d + 16, orig_sz);         /* image_size */
	memcpy(d + 24, "sha256", 6);       /* hash_algorithm[32] */
	put_be32(d + 56, (uint32_t)plen);  /* partition_name_len */
	put_be32(d + 60, 32);              /* salt_len */
	put_be32(d + 64, 32);              /* digest_len */
	put_be32(d + 68, 0);               /* flags */
	/* d + 72 .. d + 131 = reserved[60] (zeros) */
	memcpy(d + 132, part_name, plen);
	memcpy(d + 132 + plen, salt, 32);
	memcpy(d + 132 + plen + 32, digest, 32);

	/* Build 64-byte AvbFooter */
	memset(ftr, 0, sizeof(ftr));
	memcpy(ftr, "AVBf", 4);
	put_be32(ftr + 4, 1);
	put_be32(ftr + 8, 0);
	put_be64(ftr + 12, orig_sz);
	put_be64(ftr + 20, vbm_off);
	put_be64(ftr + 28, vbm_sz);

	/* Append padding -> AVB0 -> zero fill -> AVBf */
	if (fseeko(fp, (off_t)orig_sz, SEEK_SET) != 0) {
		perror("ak3_avbfooter: seek");
		fclose(fp);
		return 1;
	}
	if (vbm_off > orig_sz) {
		size_t pad = (size_t)(vbm_off - orig_sz);
		if (fwrite(zeros, 1, pad, fp) != pad) {
			perror("ak3_avbfooter: write pad");
			fclose(fp);
			return 1;
		}
	}
	if (fwrite(vbm, 1, (size_t)vbm_sz, fp) != (size_t)vbm_sz) {
		perror("ak3_avbfooter: write vbmeta");
		fclose(fp);
		return 1;
	}
	gap = (part_sz - 64) - (vbm_off + vbm_sz);
	while (gap > 0) {
		size_t w = gap > sizeof(zeros) ? sizeof(zeros) : (size_t)gap;
		if (fwrite(zeros, 1, w, fp) != w) {
			perror("ak3_avbfooter: write zero fill");
			fclose(fp);
			return 1;
		}
		gap -= w;
	}
	if (fwrite(ftr, 1, 64, fp) != 64 || fflush(fp) != 0) {
		perror("ak3_avbfooter: write footer");
		fclose(fp);
		return 1;
	}

	/* Round-trip on-disk verification */
	if (fseeko(fp, (off_t)(part_sz - 64), SEEK_SET) != 0 ||
	    fread(rftr, 1, 64, fp) != 64 ||
	    memcmp(rftr, "AVBf", 4) != 0 ||
	    get_be64(rftr + 12) != orig_sz ||
	    get_be64(rftr + 20) != vbm_off ||
	    get_be64(rftr + 28) != vbm_sz ||
	    hash_file_range(fp, salt, orig_sz, vdigest) != 0 ||
	    memcmp(vdigest, digest, 32) != 0) {
		fprintf(stderr, "ak3_avbfooter: round-trip verification FAILED!\n");
		fclose(fp);
		return 1;
	}

	fclose(fp);
	printf("ak3_avbfooter: OK part=%s orig=%llu vbm_off=0x%llx total=%llu\n",
	       part_name, (unsigned long long)orig_sz,
	       (unsigned long long)vbm_off, (unsigned long long)part_sz);
	return 0;
}
