#pragma once
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>

#define INDEX_BATCH 16
typedef struct { char *bytes; size_t length; } PageText;
void ox_extract_batch(int fd, uint64_t length, uint32_t first, unsigned count,
                      PageText *text, const atomic_bool *cancelled);
uint64_t ox_pdf_find(uint64_t doc, uint32_t number, const uint8_t *query, size_t length,
                     float *rects, size_t capacity);
uint64_t ox_unicode_hits(uint64_t doc, uint32_t page, const char *bytes, size_t size,
                         const char *query, size_t length);
