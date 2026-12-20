// SPDX-License-Identifier: GPL-2.0
/*
 * DebugFS interface (/sys/kernel/debug/pgo/vmlinux.profraw & reset)
 * Serializes LLVM 14 (raw v8) profile data for llvm-profdata merge.
 */
#define pr_fmt(fmt) "pgo: " fmt

#include <linux/kernel.h>
#include <linux/debugfs.h>
#include <linux/fs.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/vmalloc.h>
#include "pgo.h"

static struct dentry *directory;

struct prf_private_data {
	void *buffer;
	unsigned long size;
};

static inline u32 prf_get_value_record_header_size(u32 num_value_sites)
{
	u32 size = offsetof(struct llvm_prf_value_record, site_count_array) +
		   num_value_sites;

	return roundup(size, sizeof(u64));
}

static inline u32 prf_get_value_record_size(u32 num_value_sites,
					    u32 num_value_data)
{
	return prf_get_value_record_header_size(num_value_sites) +
	       sizeof(struct llvm_prf_value_data) * num_value_data;
}

static u32 prf_get_value_data_size(struct llvm_prf_data *p, u32 *num_kinds)
{
	u32 kind, site, total = sizeof(struct llvm_prf_value_node_data);
	struct llvm_prf_value_node **counters;
	u32 kinds = 0;

	counters = (struct llvm_prf_value_node **)p->values;
	for (kind = LLVM_INSTR_PROF_IPVK_FIRST;
	     kind <= LLVM_INSTR_PROF_IPVK_LAST; kind++) {
		u32 nsites = p->num_value_sites[kind];
		u32 ndata = 0;

		if (!nsites)
			continue;

		if (counters) {
			for (site = 0; site < nsites; site++) {
				struct llvm_prf_value_node *n = counters[site];

				while (n) {
					ndata++;
					n = n->next;
				}
			}
			counters += nsites;
		}

		/*
		 * LLVM 14 RawInstrProfReader::readValueProfilingData() reads a
		 * ValueProfData + ValueProfRecord for every kind with
		 * num_value_sites[kind] != 0, even when zero values were
		 * recorded at runtime (matching compiler-rt writeOneValueProfData).
		 */
		kinds++;
		total += prf_get_value_record_size(nsites, ndata);
	}

	if (num_kinds)
		*num_kinds = kinds;

	return kinds ? total : 0;
}

static unsigned long prf_buffer_size(void)
{
	struct llvm_prf_data *p;
	unsigned long size = sizeof(struct llvm_prf_header) +
			     prf_data_size() +
			     prf_cnts_size() +
			     prf_names_size() +
			     prf_get_padding(prf_names_size());

	for (p = __llvm_prf_data_start; p < __llvm_prf_data_end; p++)
		size += prf_get_value_data_size(p, NULL);

	return roundup(size, sizeof(u64));
}

static void prf_fill_header(void **buffer)
{
	struct llvm_prf_header *header = *(struct llvm_prf_header **)buffer;

	header->magic = LLVM_INSTR_PROF_RAW_MAGIC_64;
	header->version = LLVM_VARIANT_MASK_IR_PROF | LLVM_INSTR_PROF_RAW_VERSION;
#if LLVM_INSTR_PROF_RAW_VERSION >= 7
	header->binary_ids_size = 0;
#endif
	header->data_size = prf_data_count();
#if LLVM_INSTR_PROF_RAW_VERSION >= 8
	header->padding_bytes_before_counters = 0;
#endif
	header->counters_size = prf_cnts_count();
#if LLVM_INSTR_PROF_RAW_VERSION >= 8
	header->padding_bytes_after_counters = 0;
#endif
	header->names_size = prf_names_size();
	header->counters_delta = (u64)__llvm_prf_cnts_start -
				 (u64)__llvm_prf_data_start;
	header->names_delta = (u64)__llvm_prf_names_start;
	header->value_kind_last = LLVM_INSTR_PROF_IPVK_LAST;

	*buffer += sizeof(*header);
}

static void prf_copy_to_buffer(void **buffer, void *src, unsigned long size)
{
	memcpy(*buffer, src, size);
	*buffer += size;
}

static void prf_serialize_values(void **buffer, unsigned long buf_end)
{
	struct llvm_prf_data *p;

	for (p = __llvm_prf_data_start; p < __llvm_prf_data_end; p++) {
		u32 num_kinds = 0;
		u32 vsize = prf_get_value_data_size(p, &num_kinds);
		struct llvm_prf_value_node_data *vdata;
		struct llvm_prf_value_node **counters;
		u32 kind, site;

		if (!vsize || (unsigned long)(*buffer) + vsize > buf_end)
			continue;

		vdata = *buffer;
		vdata->total_size = vsize;
		vdata->num_value_kinds = num_kinds;
		*buffer += sizeof(*vdata);

		counters = (struct llvm_prf_value_node **)p->values;
		for (kind = LLVM_INSTR_PROF_IPVK_FIRST;
		     kind <= LLVM_INSTR_PROF_IPVK_LAST; kind++) {
			u32 nsites = p->num_value_sites[kind];
			struct llvm_prf_value_record *rec;
			struct llvm_prf_value_data *vd;

			if (!nsites)
				continue;

			rec = *buffer;
			rec->kind = kind;
			rec->num_value_sites = nsites;
			vd = (struct llvm_prf_value_data *)((u8 *)rec +
				prf_get_value_record_header_size(nsites));

			if (counters) {
				for (site = 0; site < nsites; site++) {
					struct llvm_prf_value_node *n = counters[site];
					u8 cnt = 0;

					while (n) {
						vd->value = n->value;
						vd->count = n->count;
						vd++;
						cnt++;
						n = n->next;
					}
					rec->site_count_array[site] = cnt;
				}
				counters += nsites;
			}

			*buffer = (void *)vd;
		}
	}
}

static int prf_serialize(struct prf_private_data *p, size_t buf_size)
{
	unsigned long flags;
	void *buffer;
	unsigned long buf_end;

	p->buffer = vzalloc(buf_size);
	if (!p->buffer)
		return -ENOMEM;

	flags = prf_lock();
	if (buf_size < prf_buffer_size()) {
		prf_unlock(flags);
		vfree(p->buffer);
		p->buffer = NULL;
		return -EAGAIN;
	}

	buffer = p->buffer;
	buf_end = (unsigned long)p->buffer + buf_size;

	prf_fill_header(&buffer);
	prf_copy_to_buffer(&buffer, __llvm_prf_data_start, prf_data_size());
	prf_copy_to_buffer(&buffer, __llvm_prf_cnts_start, prf_cnts_size());
	prf_copy_to_buffer(&buffer, __llvm_prf_names_start, prf_names_size());
	buffer += prf_get_padding(prf_names_size());
	prf_serialize_values(&buffer, buf_end);

	p->size = (unsigned long)buffer - (unsigned long)p->buffer;
	prf_unlock(flags);

	return 0;
}

static int prf_open(struct inode *inode, struct file *file)
{
	struct prf_private_data *data;
	unsigned long flags;
	size_t buf_size;
	int err;

	data = kzalloc(sizeof(*data), GFP_KERNEL);
	if (!data)
		return -ENOMEM;

	flags = prf_lock();
	buf_size = prf_buffer_size();
	prf_unlock(flags);

	/* Add small margin for concurrent value-profile allocations between lock drops */
	buf_size += PAGE_SIZE * 64;

	err = prf_serialize(data, buf_size);
	if (err) {
		kfree(data);
		return err;
	}

	file->private_data = data;
	return 0;
}

static ssize_t prf_read(struct file *file, char __user *buf, size_t count,
			loff_t *ppos)
{
	struct prf_private_data *data = file->private_data;

	return simple_read_from_buffer(buf, count, ppos, data->buffer,
				       data->size);
}

static int prf_release(struct inode *inode, struct file *file)
{
	struct prf_private_data *data = file->private_data;

	if (data) {
		vfree(data->buffer);
		kfree(data);
	}
	return 0;
}

static const struct file_operations prf_ops = {
	.owner		= THIS_MODULE,
	.open		= prf_open,
	.read		= prf_read,
	.llseek		= default_llseek,
	.release	= prf_release,
};

static ssize_t reset_write(struct file *file, const char __user *addr,
			   size_t len, loff_t *pos)
{
	struct llvm_prf_data *data;
	unsigned long flags;

	flags = prf_lock();
	memset(__llvm_prf_cnts_start, 0, prf_cnts_size());
	for (data = __llvm_prf_data_start; data < __llvm_prf_data_end; data++) {
		if (data->values) {
			u32 nsites = data->num_value_sites[0] +
				     data->num_value_sites[1];
			memset(data->values, 0,
			       nsites * sizeof(struct llvm_prf_value_node *));
		}
	}
	memset(__llvm_prf_vnds_start, 0, prf_vnds_size());
	prf_reset_nodes();
	prf_unlock(flags);

	return len;
}

static const struct file_operations prf_reset_ops = {
	.owner		= THIS_MODULE,
	.write		= reset_write,
	.llseek		= noop_llseek,
};

static int __init pgo_init(void)
{
	directory = debugfs_create_dir("pgo", NULL);
	if (!directory)
		goto err_remove;

	if (!debugfs_create_file("vmlinux.profraw", 0400, directory, NULL,
				 &prf_ops))
		goto err_remove;

	if (!debugfs_create_file("reset", 0200, directory, NULL,
				 &prf_reset_ops))
		goto err_remove;

	pr_info("Clang PGO v%d debugfs ready (/sys/kernel/debug/pgo/vmlinux.profraw, data=%lu cnts=%lu)\n",
		LLVM_INSTR_PROF_RAW_VERSION, prf_data_count(), prf_cnts_count());
	return 0;

err_remove:
	pr_err("failed to initialize debugfs\n");
	debugfs_remove_recursive(directory);
	return -ENOMEM;
}

static void __exit pgo_exit(void)
{
	debugfs_remove_recursive(directory);
}

module_init(pgo_init);
module_exit(pgo_exit);
