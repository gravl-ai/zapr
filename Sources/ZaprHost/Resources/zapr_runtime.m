// zapr runtime: the half of zapr that lives inside the app.
//
// `zapr run` injects this library when it launches the app in the simulator. The library
// connects back to the `zapr` tool and waits. For each change the tool sends a small dylib that
// holds the recompiled files (a "patch"), and this code makes the running app use it:
//
//   1. load the patch with dlopen;
//   2. check that no type in the patch has a different memory layout from the same type in the
//      app (if one has, objects already in memory do not fit the new code, so the patch is
//      refused and the tool relaunches the app instead);
//   3. keep one identity for each class: the class already in the app gets the patch's methods,
//      and new code is pointed back at that class, so `as?` casts and existing objects keep
//      working;
//   4. redirect each old function to its new version by replacing the old function's first
//      instruction with a branch. Every caller is covered: direct calls, private functions,
//      closures that already exist, vtables, witness tables and Objective-C method lists. The
//      app needs no linker flag for this.
//
// The file is plain Objective-C with no dependency other than the system, so the tool can
// compile it for any simulator SDK.

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <libkern/OSCacheControl.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <sys/socket.h>
#import <sys/stat.h>

#if !__LP64__
#error "zapr supports 64-bit targets only"
#endif

#define ZAPR_PROTOCOL_VERSION 1

// MARK: - Logging

static BOOL g_verbose = NO;
static void zapr_send(NSDictionary *message);

static void zapr_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void zapr_log(NSString *format, ...) {
    if (!g_verbose) return;
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    zapr_send(@{@"t": @"log", @"m": text});
}

// MARK: - Images

typedef struct {
    uint64_t hash;
    const char *name;
    uintptr_t address;
    uint8_t kind; // 0: function, 1: async function pointer record, 2: full type metadata, 3: type metadata address point
} zapr_symbol;

typedef struct zapr_image {
    const struct mach_header_64 *header;
    intptr_t slide;
    char *path;
    int generation; // 0: part of the app as launched; n: the nth patch
    uintptr_t start, end; // every mapped segment
    uintptr_t textStart, textEnd; // __TEXT,__text
    uint8_t textSection; // ordinal of __TEXT,__text in the symbol table
    const struct nlist_64 *nlist;
    uint32_t nlistCount;
    const char *strings;
    uint32_t stringsSize;
    const int32_t *types;
    size_t typeCount;
    const int32_t *protocols;
    size_t protocolCount;
    void *const *classes;
    size_t classCount;
    // Pairs of (symbol name, slot) that the tool's object rewriter made. See ObjectRewriter.swift.
    void *const *binds;
    size_t bindCount;
    // Names of the accessors of global variables that keep their storage.
    const char *const *keeps;
    size_t keepCount;
    // Swift functions, async function pointer records and type metadata, by name.
    zapr_symbol *symbols;
    uint32_t symbolCount;
    uint32_t *table;
    uint32_t tableMask;
    BOOL indexed;
    // LC_FUNCTION_STARTS, decoded on first use into `functions`: where each function begins.
    const uint8_t *functionStartsData;
    uint32_t functionStartsSize;
    uintptr_t *functions;
    uint32_t functionCount;
    BOOL functionsDecoded;
} zapr_image;

static zapr_image **g_images;
static size_t g_imageCount, g_imageCapacity;
static char g_bundleDirectory[PATH_MAX];
static NSArray<NSString *> *g_extraImageDirectories;
static int g_generation;

static uint64_t zapr_hash(const char *text) {
    uint64_t hash = 1469598103934665603ULL;
    for (const unsigned char *p = (const unsigned char *)text; *p; p++) {
        hash = (hash ^ *p) * 1099511628211ULL;
    }
    return hash ? hash : 1;
}

static BOOL zapr_parse_image(zapr_image *image) {
    const struct mach_header_64 *header = image->header;
    if (header->magic != MH_MAGIC_64) return NO;
    const struct load_command *command = (const struct load_command *)(header + 1);
    const struct symtab_command *symtab = NULL;
    const struct linkedit_data_command *functionStarts = NULL;
    uint64_t linkeditAddress = 0, linkeditOffset = 0;
    BOOL hasLinkedit = NO;
    uint8_t ordinal = 0;
    image->start = UINTPTR_MAX;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (strcmp(segment->segname, SEG_PAGEZERO) != 0 && segment->vmsize) {
                uintptr_t low = (uintptr_t)segment->vmaddr + image->slide;
                if (low < image->start) image->start = low;
                if (low + segment->vmsize > image->end) image->end = low + (uintptr_t)segment->vmsize;
            }
            if (strcmp(segment->segname, SEG_LINKEDIT) == 0) {
                linkeditAddress = segment->vmaddr;
                linkeditOffset = segment->fileoff;
                hasLinkedit = YES;
            }
            const struct section_64 *section = (const struct section_64 *)(segment + 1);
            for (uint32_t s = 0; s < segment->nsects; s++, section++) {
                ordinal++;
                uintptr_t address = (uintptr_t)section->addr + image->slide;
                if (strncmp(section->segname, "__TEXT", 16) == 0) {
                    if (strncmp(section->sectname, "__text", 16) == 0) {
                        image->textStart = address;
                        image->textEnd = address + (uintptr_t)section->size;
                        image->textSection = ordinal;
                    } else if (strncmp(section->sectname, "__swift5_types", 16) == 0) {
                        image->types = (const int32_t *)address;
                        image->typeCount = (size_t)section->size / sizeof(int32_t);
                    } else if (strncmp(section->sectname, "__swift5_protos", 16) == 0) {
                        image->protocols = (const int32_t *)address;
                        image->protocolCount = (size_t)section->size / sizeof(int32_t);
                    }
                } else if (strncmp(section->sectname, "__objc_classlist", 16) == 0) {
                    image->classes = (void *const *)address;
                    image->classCount = (size_t)section->size / sizeof(void *);
                } else if (strncmp(section->sectname, "__zapr_bind", 16) == 0) {
                    image->binds = (void *const *)address;
                    image->bindCount = (size_t)section->size / (2 * sizeof(void *));
                } else if (strncmp(section->sectname, "__zapr_keep", 16) == 0) {
                    image->keeps = (const char *const *)address;
                    image->keepCount = (size_t)section->size / sizeof(void *);
                }
            }
        } else if (command->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)command;
        } else if (command->cmd == LC_FUNCTION_STARTS) {
            functionStarts = (const struct linkedit_data_command *)command;
        }
        command = (const struct load_command *)((const char *)command + command->cmdsize);
    }
    if (symtab && hasLinkedit) {
        uintptr_t base = (uintptr_t)image->slide + (uintptr_t)linkeditAddress - (uintptr_t)linkeditOffset;
        image->nlist = (const struct nlist_64 *)(base + symtab->symoff);
        image->nlistCount = symtab->nsyms;
        image->strings = (const char *)(base + symtab->stroff);
        image->stringsSize = symtab->strsize;
    }
    if (functionStarts && hasLinkedit) {
        uintptr_t base = (uintptr_t)image->slide + (uintptr_t)linkeditAddress - (uintptr_t)linkeditOffset;
        image->functionStartsData = (const uint8_t *)(base + functionStarts->dataoff);
        image->functionStartsSize = functionStarts->datasize;
    }
    return image->textStart != 0;
}

static BOOL zapr_has_suffix(const char *text, const char *suffix) {
    size_t length = strlen(text), suffixLength = strlen(suffix);
    return length >= suffixLength && memcmp(text + length - suffixLength, suffix, suffixLength) == 0;
}

/// Builds the name lookup for an image's Swift functions. Done once per image, on first use.
static void zapr_index_image(zapr_image *image) {
    if (image->indexed) return;
    image->indexed = YES;
    uint32_t capacity = 1024, count = 0;
    zapr_symbol *symbols = malloc(capacity * sizeof(zapr_symbol));
    for (uint32_t i = 0; i < image->nlistCount; i++) {
        const struct nlist_64 *entry = &image->nlist[i];
        if (entry->n_type & N_STAB) continue;
        if ((entry->n_type & N_TYPE) != N_SECT) continue;
        if (entry->n_un.n_strx >= image->stringsSize) continue;
        const char *name = image->strings + entry->n_un.n_strx;
        if (name[0] != '_' || name[1] != '$' || (name[2] != 's' && name[2] != 'S')) continue;
        uint8_t kind;
        if (entry->n_sect == image->textSection) {
            kind = 0;
        } else if (zapr_has_suffix(name, "Tu")) {
            kind = 1;
        } else if (zapr_has_suffix(name, "Mf")) {
            kind = 2;
        } else if (zapr_has_suffix(name, "CN") || zapr_has_suffix(name, "VN") || zapr_has_suffix(name, "ON")) {
            kind = 3;
        } else {
            continue;
        }
        if (count == capacity) {
            capacity *= 2;
            symbols = realloc(symbols, capacity * sizeof(zapr_symbol));
        }
        symbols[count++] = (zapr_symbol){zapr_hash(name), name, (uintptr_t)entry->n_value + image->slide, kind};
    }
    uint32_t tableSize = 16;
    while (tableSize < count * 2) tableSize *= 2;
    uint32_t *table = calloc(tableSize, sizeof(uint32_t));
    for (uint32_t i = 0; i < count; i++) {
        uint32_t slot = (uint32_t)symbols[i].hash & (tableSize - 1);
        while (table[slot]) slot = (slot + 1) & (tableSize - 1);
        table[slot] = i + 1;
    }
    image->symbols = symbols;
    image->symbolCount = count;
    image->table = table;
    image->tableMask = tableSize - 1;
}

/// Calls `visit` for each symbol of `image` named `name`.
static void zapr_lookup(zapr_image *image, const zapr_symbol *wanted, void (^visit)(const zapr_symbol *found)) {
    zapr_index_image(image);
    uint32_t slot = (uint32_t)wanted->hash & image->tableMask;
    while (image->table[slot]) {
        const zapr_symbol *candidate = &image->symbols[image->table[slot] - 1];
        if (candidate->hash == wanted->hash && candidate->kind == wanted->kind && strcmp(candidate->name, wanted->name) == 0) {
            visit(candidate);
        }
        slot = (slot + 1) & image->tableMask;
    }
}

static zapr_image *zapr_image_for_header(const struct mach_header_64 *header) {
    for (size_t i = 0; i < g_imageCount; i++) {
        if (g_images[i]->header == header) return g_images[i];
    }
    return NULL;
}

static zapr_image *zapr_add_image(const struct mach_header_64 *header, intptr_t slide, const char *path, int generation) {
    zapr_image *image = calloc(1, sizeof(zapr_image));
    image->header = header;
    image->slide = slide;
    image->path = strdup(path ?: "");
    image->generation = generation;
    if (!zapr_parse_image(image)) {
        free(image->path);
        free(image);
        return NULL;
    }
    if (g_imageCount == g_imageCapacity) {
        g_imageCapacity = g_imageCapacity ? g_imageCapacity * 2 : 16;
        g_images = realloc(g_images, g_imageCapacity * sizeof(zapr_image *));
    }
    g_images[g_imageCount++] = image;
    return image;
}

static BOOL zapr_is_app_image(const char *path) {
    if (!path) return NO;
    size_t length = strlen(g_bundleDirectory);
    if (length && strncmp(path, g_bundleDirectory, length) == 0 && path[length] == '/') return YES;
    for (NSString *directory in g_extraImageDirectories) {
        const char *prefix = directory.fileSystemRepresentation;
        if (*prefix && strncmp(path, prefix, strlen(prefix)) == 0) return YES;
    }
    return NO;
}

/// Finds the app's own images. The app's code may load after this library does (Xcode's debug
/// builds keep it in `<App>.debug.dylib`), so this runs before every patch.
static void zapr_collect_app_images(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!header || zapr_image_for_header(header)) continue;
        const char *name = _dyld_get_image_name(i);
        if (!zapr_is_app_image(name)) continue;
        zapr_add_image(header, _dyld_get_image_vmaddr_slide(i), name, 0);
    }
}

static BOOL zapr_in_any_text(uintptr_t address) {
    for (size_t i = 0; i < g_imageCount; i++) {
        if (address >= g_images[i]->textStart && address < g_images[i]->textEnd) return YES;
    }
    return NO;
}

// MARK: - Writing to code pages

typedef struct {
    uintptr_t address;
    uint32_t value;
} zapr_write;

static int zapr_compare_writes(const void *a, const void *b) {
    uintptr_t x = ((const zapr_write *)a)->address, y = ((const zapr_write *)b)->address;
    return x < y ? -1 : (x > y ? 1 : 0);
}

/// Writes 32-bit values into read-only, executable pages.
///
/// A page is never made non-executable, because another thread may be running code in it. A
/// private copy of the page is changed and then mapped over the original in one step.
static BOOL zapr_write_code(zapr_write *writes, size_t count, NSString **error) {
    if (!count) return YES;
    qsort(writes, count, sizeof(zapr_write), zapr_compare_writes);
    vm_size_t pageSize = vm_page_size;
    size_t index = 0;
    while (index < count) {
        vm_address_t page = writes[index].address & ~(pageSize - 1);
        vm_address_t copy = 0;
        kern_return_t result = vm_allocate(mach_task_self(), &copy, pageSize, VM_FLAGS_ANYWHERE);
        if (result != KERN_SUCCESS) {
            if (error) *error = [NSString stringWithFormat:@"vm_allocate failed (%s)", mach_error_string(result)];
            return NO;
        }
        memcpy((void *)copy, (const void *)page, pageSize);
        while (index < count && (writes[index].address & ~(pageSize - 1)) == page) {
            memcpy((void *)(copy + (writes[index].address - page)), &writes[index].value, sizeof(uint32_t));
            index++;
        }
        result = vm_protect(mach_task_self(), copy, pageSize, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        if (result == KERN_SUCCESS) {
            vm_prot_t current = VM_PROT_NONE, maximum = VM_PROT_NONE;
            vm_address_t target = page;
            result = vm_remap(mach_task_self(), &target, pageSize, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                              mach_task_self(), copy, TRUE, &current, &maximum, VM_INHERIT_COPY);
        }
        vm_deallocate(mach_task_self(), copy, pageSize);
        if (result != KERN_SUCCESS) {
            if (error) *error = [NSString stringWithFormat:@"could not replace a code page (%s)", mach_error_string(result)];
            return NO;
        }
        sys_icache_invalidate((void *)page, pageSize);
    }
    return YES;
}

// MARK: - Islands
//
// arm64's `b` reaches 128 MB, and a patch may load anywhere. So an old function branches to an
// "island" near it: two instructions that jump to the 64-bit address kept beside them. Islands
// come in blocks of two pages: one page of code, then one page of addresses. Pointing a
// function at a newer version later is one store into the second page.

#if defined(__arm64__)

typedef struct zapr_island_block {
    uintptr_t code;
    uint32_t used, capacity;
    struct zapr_island_block *next;
} zapr_island_block;

typedef struct {
    uintptr_t from;
    uint64_t *slot;
} zapr_redirect;

static zapr_island_block *g_islandBlocks;
static zapr_redirect *g_redirects;
static uint32_t g_redirectCount, g_redirectCapacity;
static uint32_t g_inPlaceCount; // redirects of the current patch written into the old function, for the log

#define ZAPR_BRANCH_REACH ((uintptr_t)120 << 20)
// adrp reaches 4 GB either way; a margin keeps clear of the edge.
#define ZAPR_PAGE_REACH (((uintptr_t)4 << 30) - ((uintptr_t)64 << 20))

static zapr_redirect *zapr_find_redirect(uintptr_t from) {
    if (!g_redirectCapacity) return NULL;
    uint32_t mask = g_redirectCapacity - 1;
    uint32_t slot = (uint32_t)((from >> 2) * 2654435761u) & mask;
    while (g_redirects[slot].from) {
        if (g_redirects[slot].from == from) return &g_redirects[slot];
        slot = (slot + 1) & mask;
    }
    return NULL;
}

static void zapr_insert_redirect(uintptr_t from, uint64_t *literal) {
    if ((g_redirectCount + 1) * 2 > g_redirectCapacity) {
        uint32_t oldCapacity = g_redirectCapacity;
        zapr_redirect *old = g_redirects;
        g_redirectCapacity = oldCapacity ? oldCapacity * 2 : 1024;
        g_redirects = calloc(g_redirectCapacity, sizeof(zapr_redirect));
        g_redirectCount = 0;
        for (uint32_t i = 0; i < oldCapacity; i++) {
            if (old[i].from) zapr_insert_redirect(old[i].from, old[i].slot);
        }
        free(old);
    }
    uint32_t mask = g_redirectCapacity - 1;
    uint32_t slot = (uint32_t)((from >> 2) * 2654435761u) & mask;
    while (g_redirects[slot].from) slot = (slot + 1) & mask;
    g_redirects[slot] = (zapr_redirect){from, literal};
    g_redirectCount++;
}

static BOOL zapr_within(uintptr_t a, uintptr_t b, uintptr_t reach) {
    return (a > b ? a - b : b - a) < reach;
}

/// Allocates a block in free address space within `reach` of `near`.
static zapr_island_block *zapr_allocate_island_block(uintptr_t near, uintptr_t reach) {
    vm_size_t pageSize = vm_page_size;
    vm_size_t blockSize = pageSize * 2;
    uintptr_t low = near > reach ? near - reach : pageSize;
    uintptr_t high = near + reach;
    low = (low + pageSize - 1) & ~(pageSize - 1);
    vm_address_t cursor = low;
    while (cursor < high) {
        vm_address_t regionStart = cursor;
        vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t result = vm_region_64(mach_task_self(), &regionStart, &regionSize, VM_REGION_BASIC_INFO_64,
                                            (vm_region_info_t)&info, &infoCount, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        uintptr_t gapEnd = (result == KERN_SUCCESS) ? regionStart : high;
        if (gapEnd > high) gapEnd = high;
        if (gapEnd >= cursor + blockSize) {
            // Take the end of the gap that is nearer to the code.
            vm_address_t address = (near >= gapEnd) ? gapEnd - blockSize : cursor;
            if (vm_allocate(mach_task_self(), &address, blockSize, VM_FLAGS_FIXED) == KERN_SUCCESS) {
                uint32_t capacity = (uint32_t)(pageSize / 8);
                uint32_t *code = (uint32_t *)address;
                uint32_t load = 0x58000000u | (((uint32_t)(pageSize / 4) & 0x7ffffu) << 5) | 16u; // ldr x16, <pc + page size>
                for (uint32_t i = 0; i < capacity; i++) {
                    code[i * 2] = load;
                    code[i * 2 + 1] = 0xd61f0200u; // br x16
                }
                if (vm_protect(mach_task_self(), address, pageSize, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
                    vm_deallocate(mach_task_self(), address, blockSize);
                    return NULL;
                }
                sys_icache_invalidate((void *)address, pageSize);
                zapr_island_block *block = calloc(1, sizeof(zapr_island_block));
                block->code = address;
                block->capacity = capacity;
                block->next = g_islandBlocks;
                g_islandBlocks = block;
                return block;
            }
        }
        if (result != KERN_SUCCESS) break;
        cursor = regionStart + regionSize;
    }
    return NULL;
}

/// A block with a free island within `reach` of `from`, allocated when there is none. With
/// `fresh`, only a block whose first island is free: its address is the start of a page.
static zapr_island_block *zapr_island_block_near(uintptr_t from, uintptr_t reach, BOOL fresh) {
    for (zapr_island_block *block = g_islandBlocks; block; block = block->next) {
        if (fresh ? block->used != 0 : block->used == block->capacity) continue;
        uintptr_t island = block->code + block->used * 8;
        if (zapr_within(island, from, reach) && zapr_within(island + vm_page_size, from, reach)) return block;
    }
    zapr_island_block *block = zapr_allocate_island_block(from, reach);
    if (!block) return NULL;
    return zapr_within(block->code, from, reach) && zapr_within(block->code + 2 * vm_page_size, from, reach) ? block : NULL;
}

/// Takes the next island of `block` and points it at `to`. Returns the island's address.
static uintptr_t zapr_take_island(zapr_island_block *block, uintptr_t from, uintptr_t to) {
    uint32_t index = block->used++;
    uint64_t *literal = (uint64_t *)(block->code + vm_page_size + index * 8);
    *literal = (uint64_t)to;
    zapr_insert_redirect(from, literal);
    return block->code + index * 8;
}

static void zapr_append_write(zapr_write **writes, size_t *writeCount, size_t *writeCapacity, uintptr_t address, uint32_t value) {
    if (*writeCount == *writeCapacity) {
        *writeCapacity = *writeCapacity ? *writeCapacity * 2 : 256;
        *writes = realloc(*writes, *writeCapacity * sizeof(zapr_write));
    }
    (*writes)[(*writeCount)++] = (zapr_write){address, value};
}

static int zapr_compare_addresses(const void *a, const void *b) {
    uintptr_t x = *(const uintptr_t *)a, y = *(const uintptr_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

/// Where the function that starts at `start` ends, from the image's LC_FUNCTION_STARTS, or 0
/// when `start` is not the start of a function there.
static uintptr_t zapr_function_end(zapr_image *image, uintptr_t start) {
    if (!image->functionsDecoded) {
        image->functionsDecoded = YES;
        const uint8_t *p = image->functionStartsData, *end = p + image->functionStartsSize;
        uint32_t capacity = 0;
        // The first offset counts from the start of __TEXT, which is the Mach-O header.
        uintptr_t address = (uintptr_t)image->header;
        while (p && p < end) {
            uint64_t delta = 0;
            int shift = 0;
            uint8_t byte;
            do {
                byte = *p++;
                delta |= (uint64_t)(byte & 0x7f) << shift;
                shift += 7;
            } while ((byte & 0x80) && p < end && shift < 64);
            if (!delta) break;
            address += (uintptr_t)delta;
            if (image->functionCount == capacity) {
                capacity = capacity ? capacity * 2 : 4096;
                image->functions = realloc(image->functions, capacity * sizeof(uintptr_t));
            }
            image->functions[image->functionCount++] = address;
        }
        if (image->functionCount) qsort(image->functions, image->functionCount, sizeof(uintptr_t), zapr_compare_addresses);
    }
    uint32_t low = 0, high = image->functionCount;
    while (low < high) {
        uint32_t middle = low + (high - low) / 2;
        if (image->functions[middle] < start) low = middle + 1; else high = middle;
    }
    if (low == image->functionCount || image->functions[low] != start) return 0;
    uintptr_t next = low + 1 < image->functionCount ? image->functions[low + 1] : image->textEnd;
    return next < image->textEnd ? next : image->textEnd;
}

/// The target of a direct branch at `pc` (b, bl, b.cond, cbz, cbnz, tbz, tbnz), or 0.
static uintptr_t zapr_branch_target(uint32_t instruction, uintptr_t pc) {
    int64_t offset;
    if ((instruction & 0x7c000000u) == 0x14000000u) { // b, bl
        offset = (int64_t)((int32_t)(instruction << 6) >> 6) * 4;
    } else if ((instruction & 0xff000010u) == 0x54000000u || (instruction & 0x7e000000u) == 0x34000000u) { // b.cond, cbz, cbnz
        offset = (int64_t)((int32_t)((instruction >> 5) << 13) >> 13) * 4;
    } else if ((instruction & 0x7e000000u) == 0x36000000u) { // tbz, tbnz
        offset = (int64_t)((int32_t)((instruction >> 5) << 18) >> 18) * 4;
    } else {
        return 0;
    }
    return (uintptr_t)((int64_t)pc + offset);
}

/// How many bytes at the start of the function at `from` may be replaced: 0 when the function is
/// unknown, else up to `wanted`, less when a thread could be inside the bytes after that:
/// a call among them (its return address is the next one), or a branch of the function into
/// them. The bytes must also be on one page, because each page changes in one step.
static uintptr_t zapr_replaceable_bytes(uintptr_t from, uintptr_t wanted) {
    zapr_image *image = NULL;
    for (size_t i = 0; i < g_imageCount; i++) {
        if (from >= g_images[i]->textStart && from < g_images[i]->textEnd) { image = g_images[i]; break; }
    }
    if (!image || (from & 3)) return 0;
    uintptr_t end = zapr_function_end(image, from);
    if (!end) return 0;
    uintptr_t length = wanted;
    if (end - from < length) length = end - from;
    uintptr_t pageEnd = (from & ~((uintptr_t)vm_page_size - 1)) + vm_page_size;
    if (pageEnd - from < length) length = pageEnd - from;
    for (uintptr_t pc = from; pc < end; pc += 4) {
        uint32_t instruction = *(const uint32_t *)pc;
        BOOL call = (instruction & 0xfc000000u) == 0x94000000u || (instruction & 0xfffffc1fu) == 0xd63f0000u; // bl, blr
        if (call && pc + 4 - from < length) length = pc + 4 - from;
        uintptr_t target = zapr_branch_target(instruction, pc);
        if (target > from && target - from < length) length = target - from;
    }
    return length;
}

/// adrp x16 of the 4 KB page that holds `target`, for an instruction at `pc`.
static uint32_t zapr_adrp_x16(uintptr_t pc, uintptr_t target) {
    int64_t pages = ((int64_t)(target & ~(uintptr_t)0xfff) - (int64_t)(pc & ~(uintptr_t)0xfff)) >> 12;
    return 0x90000000u | (((uint32_t)pages & 3u) << 29) | ((((uint32_t)pages >> 2) & 0x7ffffu) << 5) | 16u;
}

/// Makes `from` jump to `to` with a jump written into the old function itself, for a function
/// that no island can reach with `b`. The jump goes through an island's address slot, which an
/// adrp reaches within 4 GB:
///
///     adrp x16, slot@page ; ldr x16, [x16, slot@pageoff] ; br x16      (12 bytes)
///
/// A function with only 8 replaceable bytes gets `adrp x16, island ; br x16` instead, to an
/// island that starts a page. Fewer bytes than that: refused.
static BOOL zapr_redirect_in_place(uintptr_t from, uintptr_t to, zapr_write **writes, size_t *writeCount, size_t *writeCapacity) {
    uintptr_t length = zapr_replaceable_bytes(from, 12);
    if (length >= 12) {
        zapr_island_block *block = zapr_island_block_near(from, ZAPR_PAGE_REACH, NO);
        if (!block) return NO;
        zapr_take_island(block, from, to);
        uintptr_t slot = block->code + vm_page_size + (block->used - 1) * 8;
        zapr_append_write(writes, writeCount, writeCapacity, from, zapr_adrp_x16(from, slot));
        zapr_append_write(writes, writeCount, writeCapacity, from + 4, 0xf9400000u | ((uint32_t)((slot & 0xfff) / 8) << 10) | (16u << 5) | 16u); // ldr x16, [x16, #off]
        zapr_append_write(writes, writeCount, writeCapacity, from + 8, 0xd61f0200u); // br x16
    } else if (length >= 8) {
        zapr_island_block *block = zapr_island_block_near(from, ZAPR_PAGE_REACH, YES);
        if (!block) return NO;
        uintptr_t island = zapr_take_island(block, from, to);
        zapr_append_write(writes, writeCount, writeCapacity, from, zapr_adrp_x16(from, island));
        zapr_append_write(writes, writeCount, writeCapacity, from + 4, 0xd61f0200u); // br x16
    } else {
        return NO;
    }
    g_inPlaceCount++;
    return YES;
}

/// Makes `from` jump to `to`. The first redirect of a function adds writes to `writes`; later
/// ones change the island's address slot.
static BOOL zapr_redirect_function(uintptr_t from, uintptr_t to, zapr_write **writes, size_t *writeCount, size_t *writeCapacity) {
    zapr_redirect *existing = zapr_find_redirect(from);
    if (existing) {
        __atomic_store_n(existing->slot, (uint64_t)to, __ATOMIC_SEQ_CST);
        return YES;
    }
    // ZAPR_IN_PLACE_JUMPS=1 prefers jumps in the old function, so that the tests cover them on
    // an app small enough for islands.
    static int preferInPlace = -1;
    if (preferInPlace < 0) preferInPlace = getenv("ZAPR_IN_PLACE_JUMPS") != NULL;
    if (preferInPlace && zapr_redirect_in_place(from, to, writes, writeCount, writeCapacity)) return YES;
    zapr_island_block *block = zapr_island_block_near(from, ZAPR_BRANCH_REACH, NO);
    if (!block) return zapr_redirect_in_place(from, to, writes, writeCount, writeCapacity);
    uintptr_t island = zapr_take_island(block, from, to);
    int64_t delta = (int64_t)island - (int64_t)from;
    zapr_append_write(writes, writeCount, writeCapacity, from, 0x14000000u | ((uint32_t)(delta >> 2) & 0x03ffffffu)); // b island
    return YES;
}

#endif // __arm64__

// MARK: - Swift metadata
//
// Layouts below are part of Swift's stable ABI on Apple platforms.

enum {
    ZaprKindModule = 0,
    ZaprKindExtension = 1,
    ZaprKindAnonymous = 2,
    ZaprKindProtocol = 3,
    ZaprKindOpaqueType = 4,
    ZaprKindClass = 16,
    ZaprKindStruct = 17,
    ZaprKindEnum = 18,
};

static inline const void *zapr_relative(const int32_t *field) {
    int32_t offset = *field;
    return offset ? (const char *)field + offset : NULL;
}

static inline const void *zapr_relative_indirectable(const int32_t *field) {
    int32_t offset = *field;
    if (!offset) return NULL;
    uintptr_t address = (uintptr_t)field + (offset & ~1);
    return (offset & 1) ? *(const void *const *)address : (const void *)address;
}

static inline uint32_t zapr_descriptor_kind(const int32_t *descriptor) {
    return (uint32_t)descriptor[0] & 0x1f;
}

static NSString *zapr_context_path(const int32_t *descriptor, int depth);

/// A mangled type name with each reference to a type replaced by that type's path, so the same
/// type reads the same in the app and in a patch.
static NSString *zapr_type_name(const char *mangled, int depth) {
    if (!mangled) return @"";
    NSMutableString *text = [NSMutableString string];
    const unsigned char *p = (const unsigned char *)mangled;
    for (int guard = 0; *p && guard < 4096; guard++) {
        unsigned char c = *p;
        if (c >= 0x01 && c <= 0x17) {
            const int32_t *field = (const int32_t *)(p + 1);
            int32_t offset;
            memcpy(&offset, field, sizeof(offset));
            const void *target = (const char *)field + offset;
            if (c == 0x02) target = *(const void *const *)target;
            if ((c == 0x01 || c == 0x02) && target && depth < 6) {
                [text appendFormat:@"{%@}", zapr_context_path((const int32_t *)target, depth + 1) ?: @"?"];
            } else {
                [text appendFormat:@"{#%d}", c];
            }
            p += 5;
        } else if (c >= 0x18 && c <= 0x1f) {
            [text appendFormat:@"{#%d}", c];
            p += 9;
        } else {
            [text appendFormat:@"%c", c];
            p++;
        }
    }
    return text;
}

/// A name for a type that is the same for the app's copy and a patch's copy of it, for example
/// `ZaprDemo.Model`. Types that are private to a file carry the file's discriminator.
static NSString *zapr_context_path(const int32_t *descriptor, int depth) {
    if (!descriptor || depth > 12) return nil;
    uint32_t flags = (uint32_t)descriptor[0];
    uint32_t kind = flags & 0x1f;
    const int32_t *parent = zapr_relative_indirectable(&descriptor[1]);
    NSString *prefix = parent ? zapr_context_path(parent, depth + 1) : nil;
    switch (kind) {
        case ZaprKindModule: {
            const char *name = zapr_relative(&descriptor[2]);
            return name ? @(name) : nil;
        }
        case ZaprKindExtension: {
            NSString *extended = zapr_type_name(zapr_relative(&descriptor[2]), depth + 1);
            return [NSString stringWithFormat:@"%@.(extension %@)", prefix ?: @"", extended];
        }
        case ZaprKindAnonymous: {
            BOOL generic = (flags & 0x80) != 0;
            BOOL hasMangledName = (flags & 0x10000) != 0;
            if (hasMangledName && !generic) {
                return [NSString stringWithFormat:@"%@.(%@)", prefix ?: @"", zapr_type_name(zapr_relative(&descriptor[2]), depth + 1)];
            }
            return nil; // No stable name: the caller falls back to the symbol name.
        }
        case ZaprKindProtocol:
        case ZaprKindClass:
        case ZaprKindStruct:
        case ZaprKindEnum: {
            const char *name = zapr_relative(&descriptor[2]);
            if (!name) return nil;
            if (parent && !prefix) return nil;
            return [NSString stringWithFormat:@"%@.%s", prefix ?: @"", name];
        }
        default:
            return nil;
    }
}

static NSString *zapr_type_key(const int32_t *descriptor) {
    NSString *path = zapr_context_path(descriptor, 0);
    if (path) return path;
    Dl_info info;
    if (dladdr(descriptor, &info) && info.dli_sname && info.dli_saddr == (const void *)descriptor) {
        return [@"sym:" stringByAppendingString:@(info.dli_sname)];
    }
    return nil;
}

static const int32_t *zapr_type_record(const int32_t *record) {
    int32_t value = *record;
    uintptr_t address = (uintptr_t)record + (value & ~3);
    switch (value & 3) {
        case 0: return (const int32_t *)address;
        case 1: return *(const int32_t *const *)address;
        default: return NULL;
    }
}

static NSString *zapr_short_name(NSString *key) {
    NSRange dot = [key rangeOfString:@"." options:NSBackwardsSearch];
    return dot.location == NSNotFound ? key : [key substringFromIndex:dot.location + 1];
}

/// Says why objects of the old type do not fit code built for the new type, or returns nil when
/// the two have the same layout.
static NSString *zapr_layout_difference(const int32_t *old, const int32_t *new, NSString *name) {
    uint32_t kind = zapr_descriptor_kind(new);
    if (kind != zapr_descriptor_kind(old)) {
        return [NSString stringWithFormat:@"%@ is now a different kind of type", name];
    }
    NSString *noun = kind == ZaprKindEnum ? @"cases" : @"stored properties";
    const int32_t *oldFields = zapr_relative(&old[4]);
    const int32_t *newFields = zapr_relative(&new[4]);
    if (oldFields && newFields) {
        // FieldDescriptor: type name, superclass, kind (16 bits), record size (16 bits), count, records.
        NSString *oldSuper = zapr_type_name(zapr_relative(&oldFields[1]), 0);
        NSString *newSuper = zapr_type_name(zapr_relative(&newFields[1]), 0);
        if (![oldSuper isEqualToString:newSuper]) {
            return [NSString stringWithFormat:@"the superclass of %@ changed", name];
        }
        uint32_t oldCount = (uint32_t)oldFields[3], newCount = (uint32_t)newFields[3];
        uint32_t oldSize = ((uint32_t)oldFields[2] >> 16), newSize = ((uint32_t)newFields[2] >> 16);
        if (oldSize < 12 || newSize < 12) return nil;
        NSMutableArray<NSString *> *oldNames = [NSMutableArray array], *newNames = [NSMutableArray array];
        NSMutableArray<NSString *> *oldTypes = [NSMutableArray array], *newTypes = [NSMutableArray array];
        for (uint32_t i = 0; i < oldCount; i++) {
            const int32_t *record = (const int32_t *)((const char *)&oldFields[4] + (size_t)i * oldSize);
            const char *fieldName = zapr_relative(&record[2]);
            [oldNames addObject:fieldName ? @(fieldName) : @""];
            [oldTypes addObject:[NSString stringWithFormat:@"%u %@", (uint32_t)record[0], zapr_type_name(zapr_relative(&record[1]), 0)]];
        }
        for (uint32_t i = 0; i < newCount; i++) {
            const int32_t *record = (const int32_t *)((const char *)&newFields[4] + (size_t)i * newSize);
            const char *fieldName = zapr_relative(&record[2]);
            [newNames addObject:fieldName ? @(fieldName) : @""];
            [newTypes addObject:[NSString stringWithFormat:@"%u %@", (uint32_t)record[0], zapr_type_name(zapr_relative(&record[1]), 0)]];
        }
        if (![oldNames isEqualToArray:newNames]) {
            NSMutableArray<NSString *> *added = [newNames mutableCopy], *removed = [oldNames mutableCopy];
            [added removeObjectsInArray:oldNames];
            [removed removeObjectsInArray:newNames];
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            if (added.count) [parts addObject:[NSString stringWithFormat:@"added `%@`", [added componentsJoinedByString:@"`, `"]]];
            if (removed.count) [parts addObject:[NSString stringWithFormat:@"removed `%@`", [removed componentsJoinedByString:@"`, `"]]];
            if (!parts.count) [parts addObject:@"order changed"];
            return [NSString stringWithFormat:@"%@ of %@ changed (%@)", noun, name, [parts componentsJoinedByString:@", "]];
        }
        for (uint32_t i = 0; i < newCount; i++) {
            if (![oldTypes[i] isEqualToString:newTypes[i]]) {
                return [NSString stringWithFormat:@"the type of `%@` in %@ changed", newNames[i], name];
            }
        }
    } else if ((oldFields == NULL) != (newFields == NULL)) {
        return [NSString stringWithFormat:@"%@ of %@ changed", noun, name];
    }
    if (((uint32_t)old[0] & 0x80) != ((uint32_t)new[0] & 0x80)) {
        return [NSString stringWithFormat:@"%@ changed between generic and not generic", name];
    }
    if (kind == ZaprKindClass) {
        BOOL resilientSuperclass = ((uint32_t)new[0] & 0x20000000u) != 0 || ((uint32_t)old[0] & 0x20000000u) != 0;
        // [8]: members that this class adds to its metadata (vtable entries and field offsets).
        if (!resilientSuperclass && old[8] != new[8]) {
            return [NSString stringWithFormat:@"the overridable methods of %@ changed (it is not `final`, so its vtable has a different size)", name];
        }
    } else if (old[5] != new[5] || old[6] != new[6]) {
        return [NSString stringWithFormat:@"%@ of %@ changed", noun, name];
    }
    return nil;
}

/// Protocol descriptor: flags, parent, name, requirement signature count, requirement count.
static NSString *zapr_protocol_difference(const int32_t *old, const int32_t *new, NSString *name) {
    uint32_t oldCount = (uint32_t)old[4], newCount = (uint32_t)new[4];
    if (oldCount != newCount) {
        return [NSString stringWithFormat:@"the requirements of protocol %@ changed (%u before, %u now)", name, oldCount, newCount];
    }
    uint32_t signatureCount = (uint32_t)new[3];
    if ((uint32_t)old[3] != signatureCount) {
        return [NSString stringWithFormat:@"the requirements of protocol %@ changed", name];
    }
    // Requirements follow the requirement signature (12 bytes each): flags, default implementation.
    const int32_t *oldRequirements = (const int32_t *)((const char *)&old[6] + (size_t)signatureCount * 12);
    const int32_t *newRequirements = (const int32_t *)((const char *)&new[6] + (size_t)signatureCount * 12);
    for (uint32_t i = 0; i < newCount; i++) {
        if (((uint32_t)oldRequirements[i * 2] & 0x1f) != ((uint32_t)newRequirements[i * 2] & 0x1f)) {
            return [NSString stringWithFormat:@"the requirements of protocol %@ changed", name];
        }
    }
    return nil;
}

typedef struct {
    void *value;
    size_t state;
} zapr_metadata_response;

#if __has_attribute(swiftcall)
#define ZAPR_SWIFT_CC __attribute__((swiftcall))
#else
#define ZAPR_SWIFT_CC
#endif
typedef zapr_metadata_response (*zapr_metadata_accessor)(size_t request) ZAPR_SWIFT_CC;

static inline BOOL zapr_is_generic(const int32_t *descriptor) {
    return ((uint32_t)descriptor[0] & 0x80) != 0;
}

static inline BOOL zapr_is_swift_class(const uintptr_t *metadata) {
    return (metadata[4] & 0x3) != 0;
}

static inline size_t zapr_class_word_count(const uintptr_t *metadata) {
    // Word 7: class size (bytes of the whole metadata), then the offset of the address point in it.
    uint32_t classSize = (uint32_t)(metadata[7] & 0xffffffffu);
    uint32_t addressPoint = (uint32_t)(metadata[7] >> 32);
    if (classSize <= addressPoint) return 0;
    return (classSize - addressPoint) / sizeof(uintptr_t);
}

// MARK: - Demangling

typedef char *(*zapr_demangle_function)(const char *, size_t, char *, size_t *, uint32_t);

/// Whether an old function with this name may be pointed at the new function with this name.
///
/// A name fixes a function's signature only for declarations. The nth closure of a function is
/// a different closure once the function's body is edited, and what a closure or local function
/// captures is not in its name, so those are left alone: one that exists keeps its old body, and
/// new ones are made by new code. Continuations of `async` functions and coroutines belong to
/// calls that are already running the old body. Metadata accessors decide a type's identity and
/// are handled on their own.
static BOOL zapr_should_redirect(const char *symbol, zapr_demangle_function demangle) {
    if (strchr(symbol, '.')) return NO; // foo.resume.0, foo.cold.1
    if (!demangle) return NO;
    char *text = demangle(symbol + 1, strlen(symbol + 1), NULL, NULL, 0);
    if (!text) return NO;
    static const char *const refused[] = {
        "closure #",
        "partial apply",
        "resume partial function",
        "type metadata",
        "witness table accessor",
        "conformance accessor",
        "method lookup function",
        "one-time initialization function",
        "outlined ",
        "merged ",
        "coroutine continuation",
    };
    BOOL allowed = YES;
    for (size_t i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
        if (strstr(text, refused[i])) {
            allowed = NO;
            break;
        }
    }
    if (allowed) {
        // "name #1 (...) in function": a declaration that is local to a function.
        for (const char *p = strstr(text, " #"); p; p = strstr(p + 2, " #")) {
            if (p[2] >= '0' && p[2] <= '9') {
                allowed = NO;
                break;
            }
        }
    }
    free(text);
    return allowed;
}

// MARK: - Applying a patch

static NSMutableDictionary<NSString *, NSValue *> *g_types; // type key -> the descriptor that is the type's identity
static NSMutableDictionary<NSString *, NSValue *> *g_protocols;
static BOOL g_registryBuilt;

static void zapr_register_image_types(zapr_image *image, BOOL replace) {
    for (size_t i = 0; i < image->typeCount; i++) {
        const int32_t *descriptor = zapr_type_record(&image->types[i]);
        if (!descriptor) continue;
        uint32_t kind = zapr_descriptor_kind(descriptor);
        if (kind != ZaprKindClass && kind != ZaprKindStruct && kind != ZaprKindEnum) continue;
        NSString *key = zapr_type_key(descriptor);
        if (key && (replace || !g_types[key])) g_types[key] = [NSValue valueWithPointer:descriptor];
    }
    for (size_t i = 0; i < image->protocolCount; i++) {
        const int32_t *descriptor = zapr_relative_indirectable(&image->protocols[i]);
        if (!descriptor || zapr_descriptor_kind(descriptor) != ZaprKindProtocol) continue;
        NSString *key = zapr_type_key(descriptor);
        if (key && (replace || !g_protocols[key])) g_protocols[key] = [NSValue valueWithPointer:descriptor];
    }
}

static void zapr_build_registry(void) {
    if (g_registryBuilt) return;
    g_registryBuilt = YES;
    g_types = [NSMutableDictionary dictionary];
    g_protocols = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < g_imageCount; i++) zapr_register_image_types(g_images[i], NO);
}

static zapr_image *zapr_find_loaded_image(NSString *path) {
    const char *wanted = path.lastPathComponent.fileSystemRepresentation;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = count; i-- > 0;) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        const char *slash = strrchr(name, '/');
        if (strcmp(slash ? slash + 1 : name, wanted) != 0) continue;
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        return zapr_image_for_header(header) ?: zapr_add_image(header, _dyld_get_image_vmaddr_slide(i), name, -1);
    }
    return NULL;
}

/// Fills the patch's slots. Code in the patch reads the address of a type's metadata from a
/// slot. The slot gets the address of the metadata the app already uses for that type, so the
/// type is one type before and after the reload. For a type that is new, it gets the patch's own.
static BOOL zapr_bind_slots(zapr_image *patch, NSString **error) {
    for (size_t i = 0; i < patch->bindCount; i++) {
        const char *name = patch->binds[i * 2];
        uintptr_t *slot = (uintptr_t *)patch->binds[i * 2 + 1];
        if (!name || !slot) continue;
        zapr_symbol wanted = {zapr_hash(name), name, 0, zapr_has_suffix(name, "Mf") ? 2 : 3};
        __block uintptr_t address = 0;
        // Images are in the order they loaded, so the first one that has the type is its identity.
        for (size_t imageIndex = 0; imageIndex < g_imageCount && !address; imageIndex++) {
            if (g_images[imageIndex] == patch) continue;
            zapr_lookup(g_images[imageIndex], &wanted, ^(const zapr_symbol *found) {
                if (!address) address = found->address;
            });
        }
        if (!address) {
            zapr_lookup(patch, &wanted, ^(const zapr_symbol *found) {
                if (!address) address = found->address;
            });
        }
        if (!address) {
            if (error) *error = [NSString stringWithFormat:@"no metadata named %s", name];
            return NO;
        }
        *slot = address;
    }
    return YES;
}

typedef struct {
    const int32_t *oldDescriptor, *newDescriptor;
    uintptr_t *oldMetadata, *newMetadata; // NULL for generic classes
} zapr_class_pair;

/// Gives the class that the app already uses the methods of its new copy.
static void zapr_unify_class(zapr_class_pair pair, zapr_image *patch, NSMutableArray<NSString *> *notes) {
    Class oldClass = (__bridge Class)(void *)pair.oldMetadata;
    Class newClass = (__bridge Class)(void *)pair.newMetadata;

    // Objective-C methods, which is how UIKit calls into the class. This also adds methods and
    // overrides that are new.
    for (int meta = 0; meta < 2; meta++) {
        Class from = meta ? object_getClass(newClass) : newClass;
        Class to = meta ? object_getClass(oldClass) : oldClass;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(from, &count);
        for (unsigned int i = 0; i < count; i++) {
            class_replaceMethod(to, method_getName(methods[i]), method_getImplementation(methods[i]), method_getTypeEncoding(methods[i]));
        }
        free(methods);
    }
    unsigned int protocolCount = 0;
    Protocol *__unsafe_unretained *protocols = class_copyProtocolList(newClass, &protocolCount);
    for (unsigned int i = 0; i < protocolCount; i++) class_addProtocol(oldClass, protocols[i]);
    free(protocols);

    // The Swift vtable. Entries for methods that already existed reach new code through the
    // redirect of the old function. An override that is new has no old function, so the entry
    // itself changes, here and in each subclass that inherits it.
    size_t words = zapr_class_word_count(pair.oldMetadata);
    if (words != zapr_class_word_count(pair.newMetadata)) return;
    for (size_t i = 9; i < words; i++) {
        uintptr_t oldValue = pair.oldMetadata[i], newValue = pair.newMetadata[i];
        if (oldValue == newValue) continue;
        if (!(newValue >= patch->textStart && newValue < patch->textEnd)) continue;
        if (!zapr_in_any_text(oldValue)) continue;
        pair.oldMetadata[i] = newValue;
        for (size_t imageIndex = 0; imageIndex < g_imageCount; imageIndex++) {
            zapr_image *image = g_images[imageIndex];
            if (image == patch) continue;
            for (size_t c = 0; c < image->classCount; c++) {
                uintptr_t *candidate = (uintptr_t *)image->classes[c];
                if (!candidate || candidate == pair.oldMetadata || !zapr_is_swift_class(candidate)) continue;
                if (zapr_class_word_count(candidate) <= i || candidate[i] != oldValue) continue;
                const uintptr_t *ancestor = (const uintptr_t *)candidate[1];
                for (int level = 0; ancestor && level < 64; level++) {
                    if (ancestor == pair.oldMetadata) {
                        candidate[i] = newValue;
                        break;
                    }
                    ancestor = (const uintptr_t *)ancestor[1];
                }
            }
        }
    }
    (void)notes;
}

static NSDictionary *zapr_failure(NSString *kind, NSArray<NSString *> *reasons) {
    return @{@"ok": @NO, @"kind": kind, @"reasons": reasons};
}

static dispatch_group_t g_warmUp;

/// Reads the app's symbols and types ahead of the first patch, off the main thread. It only
/// reads the app's images, and a patch waits for it to finish.
static void zapr_warm_up(void) {
    g_warmUp = dispatch_group_create();
    dispatch_group_async(g_warmUp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            zapr_collect_app_images();
            for (size_t i = 0; i < g_imageCount; i++) zapr_index_image(g_images[i]);
            zapr_build_registry();
        }
    });
}

/// Loads a patch and makes the app use it. Runs on the main thread.
static NSDictionary *zapr_apply_patch(NSString *path) {
#if !defined(__arm64__)
    return zapr_failure(@"unsupported", @[@"zapr hot reload needs an arm64 simulator (Apple silicon)"]);
#else
    if (g_warmUp) dispatch_group_wait(g_warmUp, DISPATCH_TIME_FOREVER);
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    zapr_collect_app_images();
    zapr_build_registry();

    if (!dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL)) {
        return zapr_failure(@"load", @[@(dlerror() ?: "dlopen failed")]);
    }
    zapr_image *patch = zapr_find_loaded_image(path);
    if (!patch) return zapr_failure(@"internal", @[@"the patch loaded, but its image was not found"]);
    patch->generation = ++g_generation;
    NSString *bindError = nil;
    if (!zapr_bind_slots(patch, &bindError)) return zapr_failure(@"internal", @[bindError ?: @"could not bind the patch"]);
    CFAbsoluteTime loaded = CFAbsoluteTimeGetCurrent();

    // 1. Layouts. Nothing in the app is changed until every type has passed.
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    size_t pairCapacity = 16, pairCount = 0;
    zapr_class_pair *pairs = malloc(pairCapacity * sizeof(zapr_class_pair));
    for (size_t i = 0; i < patch->typeCount; i++) {
        const int32_t *descriptor = zapr_type_record(&patch->types[i]);
        if (!descriptor) continue;
        uint32_t kind = zapr_descriptor_kind(descriptor);
        if (kind != ZaprKindClass && kind != ZaprKindStruct && kind != ZaprKindEnum) continue;
        NSString *key = zapr_type_key(descriptor);
        if (!key) continue;
        const int32_t *old = g_types[key].pointerValue;
        if (!old || old == descriptor) continue;
        NSString *difference = zapr_layout_difference(old, descriptor, zapr_short_name(key));
        if (difference) {
            [reasons addObject:difference];
        } else {
            if (pairCount == pairCapacity) {
                pairCapacity *= 2;
                pairs = realloc(pairs, pairCapacity * sizeof(zapr_class_pair));
            }
            pairs[pairCount++] = (zapr_class_pair){old, descriptor, NULL, NULL};
        }
    }
    for (size_t i = 0; i < patch->protocolCount; i++) {
        const int32_t *descriptor = zapr_relative_indirectable(&patch->protocols[i]);
        if (!descriptor || zapr_descriptor_kind(descriptor) != ZaprKindProtocol) continue;
        NSString *key = zapr_type_key(descriptor);
        const int32_t *old = key ? g_protocols[key].pointerValue : NULL;
        if (!old || old == descriptor) continue;
        NSString *difference = zapr_protocol_difference(old, descriptor, zapr_short_name(key));
        if (difference) [reasons addObject:difference];
    }
    // Classes: find both copies. The patch's own copy must be realized, because that is when the
    // offsets of its stored properties are computed, and the new code reads those offsets.
    for (size_t i = 0; i < pairCount && !reasons.count; i++) {
        if (zapr_descriptor_kind(pairs[i].newDescriptor) != ZaprKindClass || zapr_is_generic(pairs[i].newDescriptor)) continue;
        uintptr_t *newMetadata = NULL;
        for (size_t c = 0; c < patch->classCount; c++) {
            uintptr_t *candidate = (uintptr_t *)patch->classes[c];
            if (candidate && zapr_is_swift_class(candidate) && candidate[8] == (uintptr_t)pairs[i].newDescriptor) {
                newMetadata = candidate;
                break;
            }
        }
        zapr_metadata_accessor oldAccessor = (zapr_metadata_accessor)zapr_relative(&pairs[i].oldDescriptor[3]);
        if (!newMetadata || !oldAccessor) continue;
        uintptr_t *oldMetadata = oldAccessor(0).value;
        if (!oldMetadata || oldMetadata == newMetadata) continue;
        class_getInstanceMethod((__bridge Class)(void *)newMetadata, @selector(description)); // realizes the class
        pairs[i].oldMetadata = oldMetadata;
        pairs[i].newMetadata = newMetadata;
        NSString *name = zapr_short_name(zapr_type_key(pairs[i].newDescriptor));
        if ((uint32_t)oldMetadata[6] != (uint32_t)newMetadata[6]) {
            [reasons addObject:[NSString stringWithFormat:@"the size of %@ changed (%u bytes before, %u now)", name,
                                (uint32_t)oldMetadata[6], (uint32_t)newMetadata[6]]];
        } else if (zapr_class_word_count(oldMetadata) != zapr_class_word_count(newMetadata)) {
            [reasons addObject:[NSString stringWithFormat:@"the overridable methods of %@ changed", name]];
        }
    }
    if (reasons.count) {
        free(pairs);
        return zapr_failure(@"layout", reasons);
    }

    // 2. One identity per type.
    __block zapr_write *writes = NULL;
    __block size_t writeCount = 0, writeCapacity = 0;
    NSUInteger classes = 0, failed = 0;
    NSMutableSet<NSNumber *> *reversed = [NSMutableSet set];
    for (size_t i = 0; i < pairCount; i++) {
        uintptr_t oldAccessor = (uintptr_t)zapr_relative(&pairs[i].oldDescriptor[3]);
        uintptr_t newAccessor = (uintptr_t)zapr_relative(&pairs[i].newDescriptor[3]);
        if (!oldAccessor || !newAccessor || oldAccessor == newAccessor) continue;
        if (pairs[i].oldMetadata) zapr_unify_class(pairs[i], patch, notes);
        // Whoever asks the patch's accessor for the type gets the type the app already has.
        if (zapr_redirect_function(newAccessor, oldAccessor, &writes, &writeCount, &writeCapacity)) {
            [reversed addObject:@(newAccessor)];
            classes++;
        } else {
            failed++;
        }
    }
    free(pairs);

    // 3. Old functions go to new functions. The accessor of a global variable that keeps its
    // value goes the other way: the patch's accessor is sent to the one that is in use, so the
    // new code reads and writes the storage the app already has.
    static NSMutableDictionary<NSString *, NSNumber *> *liveGlobals; // accessor name -> the accessor in use
    if (!liveGlobals) liveGlobals = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *kept = [NSMutableSet set];
    for (size_t i = 0; i < patch->keepCount; i++) {
        if (patch->keeps[i]) [kept addObject:@(patch->keeps[i])];
    }
    zapr_demangle_function demangle = (zapr_demangle_function)dlsym(RTLD_DEFAULT, "swift_demangle");
    zapr_log(@"patch %d: %lu types, %u symbols, %lu classes kept", patch->generation, (unsigned long)patch->typeCount,
             patch->nlistCount, (unsigned long)classes);
    zapr_index_image(patch);
    NSUInteger redirected = 0, skipped = 0, records = 0;
    for (uint32_t s = 0; s < patch->symbolCount; s++) {
        const zapr_symbol *symbol = &patch->symbols[s];
        if (symbol->kind > 1) continue;
        __block int decision = -1; // Demangling is slow, so decide only for names the app also has.
        __block NSUInteger hits = 0, misses = 0;
        BOOL isGlobalAccessor = symbol->kind == 0 && zapr_has_suffix(symbol->name, "vau");
        if (isGlobalAccessor && kept.count) {
            NSString *name = @(symbol->name);
            if ([kept containsObject:name]) {
                __block uintptr_t live = liveGlobals[name].unsignedLongValue;
                for (size_t imageIndex = 0; imageIndex < g_imageCount && !live; imageIndex++) {
                    if (g_images[imageIndex] == patch) continue;
                    zapr_lookup(g_images[imageIndex], symbol, ^(const zapr_symbol *old) {
                        if (!live) live = old->address;
                    });
                }
                if (live && live != symbol->address) {
                    if (zapr_redirect_function(symbol->address, live, &writes, &writeCount, &writeCapacity)) {
                        liveGlobals[name] = @(live);
                    } else {
                        failed++;
                    }
                    continue;
                }
            }
        }
        for (size_t imageIndex = 0; imageIndex < g_imageCount; imageIndex++) {
            zapr_image *image = g_images[imageIndex];
            if (image == patch || image->generation < 0) continue;
            zapr_lookup(image, symbol, ^(const zapr_symbol *old) {
                if (old->address == symbol->address) return;
                if (symbol->kind == 1) {
                    // Async function pointer: { relative address, size of the first frame }. Old
                    // callers read the old record, so it must ask for a frame the new code fits in.
                    const uint32_t *oldRecord = (const uint32_t *)old->address, *newRecord = (const uint32_t *)symbol->address;
                    if (newRecord[1] > oldRecord[1]) {
                        zapr_write write = {old->address + 4, newRecord[1]};
                        if (zapr_write_code(&write, 1, NULL)) hits++; else misses++;
                    }
                    return;
                }
                if (decision < 0) decision = zapr_should_redirect(symbol->name, demangle) ? 1 : 0;
                if (!decision || [reversed containsObject:@(symbol->address)]) return;
                if (zapr_redirect_function(old->address, symbol->address, &writes, &writeCount, &writeCapacity)) hits++; else misses++;
            });
        }
        if (symbol->kind == 1) {
            records += hits;
        } else {
            if (hits) redirected++;
            if (decision == 0) skipped++;
            if (hits && isGlobalAccessor) liveGlobals[@(symbol->name)] = @(symbol->address);
        }
        failed += misses;
    }
    if (failed) {
        // Nothing is written: the app keeps running the code it had.
        free(writes);
        g_inPlaceCount = 0;
        return zapr_failure(@"internal", @[[NSString stringWithFormat:@"%lu functions are out of branch reach", (unsigned long)failed]]);
    }
    NSString *writeError = nil;
    BOOL wrote = zapr_write_code(writes, writeCount, &writeError);
    free(writes);
    if (!wrote) return zapr_failure(@"internal", @[writeError ?: @"could not write to the app's code"]);
    if (g_inPlaceCount) zapr_log(@"%u functions jump to their new code from inside the old one", g_inPlaceCount);
    g_inPlaceCount = 0;

    // Types that are new in this patch become the identity later patches are compared with.
    zapr_register_image_types(patch, NO);

    CFAbsoluteTime finished = CFAbsoluteTimeGetCurrent();
    return @{
        @"ok": @YES,
        @"functions": @(redirected),
        @"classes": @(classes),
        @"kept": @(skipped),
        @"asyncRecords": @(records),
        @"loadMs": @((loaded - started) * 1000),
        @"applyMs": @((finished - loaded) * 1000),
        @"notes": notes,
    };
#endif
}

// MARK: - Connection

static int g_socket = -1;
static pthread_mutex_t g_sendLock = PTHREAD_MUTEX_INITIALIZER;

static void zapr_send(NSDictionary *message) {
    if (g_socket < 0) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    if (!data) return;
    NSMutableData *line = [data mutableCopy];
    [line appendBytes:"\n" length:1];
    pthread_mutex_lock(&g_sendLock);
    const char *bytes = line.bytes;
    size_t remaining = line.length;
    while (remaining) {
        ssize_t written = send(g_socket, bytes, remaining, 0);
        if (written <= 0) break;
        bytes += written;
        remaining -= (size_t)written;
    }
    pthread_mutex_unlock(&g_sendLock);
}

static void zapr_handle_patch(NSDictionary *message) {
    NSString *path = message[@"dylib"];
    NSNumber *identifier = message[@"id"] ?: @0;
    NSArray *files = message[@"files"] ?: @[];
    void (^apply)(void) = ^{
        NSMutableDictionary *reply;
        @try {
            reply = [zapr_apply_patch(path) mutableCopy];
        } @catch (NSException *exception) {
            reply = [zapr_failure(@"internal", @[exception.reason ?: @"exception"]) mutableCopy];
        }
        reply[@"t"] = @"result";
        reply[@"id"] = identifier;
        if ([reply[@"ok"] boolValue]) {
            NSDictionary *info = @{@"files": files, @"generation": @(g_generation)};
            CFAbsoluteTime before = CFAbsoluteTimeGetCurrent();
            @try {
                [NSNotificationCenter.defaultCenter postNotificationName:@"ZaprDidPatch" object:nil userInfo:info];
                // The name InjectionIII and InjectionNext post, so apps set up for them need no change.
                if (!getenv("ZAPR_NO_INJECTION_NOTIFICATION")) {
                    [NSNotificationCenter.defaultCenter postNotificationName:@"INJECTION_BUNDLE_NOTIFICATION" object:nil userInfo:info];
                }
            } @catch (NSException *exception) {
                reply[@"observerError"] = exception.reason ?: @"exception";
            }
            reply[@"refreshMs"] = @((CFAbsoluteTimeGetCurrent() - before) * 1000);
        }
        zapr_send(reply);
    };
    if (getenv("ZAPR_APPLY_OFF_MAIN") || NSThread.isMainThread) {
        apply();
    } else {
        dispatch_async(dispatch_get_main_queue(), apply);
    }
}

static void *zapr_connection_thread(void *context) {
    (void)context;
    pthread_setname_np("dev.zapr.connection");
    const char *port = getenv("ZAPR_PORT");
    struct sockaddr_in address = {0};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)atoi(port));
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    int yes = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        fprintf(stderr, "zapr: could not reach the zapr tool on port %s (%s). Hot reload is off.\n", port, strerror(errno));
        close(fd);
        return NULL;
    }
    g_socket = fd;
    @autoreleasepool {
        zapr_send(@{
            @"t": @"hello",
            @"v": @(ZAPR_PROTOCOL_VERSION),
            @"pid": @(getpid()),
            @"session": @(getenv("ZAPR_SESSION") ?: ""),
#if defined(__arm64__)
            @"arch": @"arm64",
#else
            @"arch": @"x86_64",
#endif
        });
        // "ready" goes out when the main queue runs its first block, which is after the app's
        // own code has loaded and `main` has started the run loop.
        dispatch_async(dispatch_get_main_queue(), ^{
            zapr_send(@{@"t": @"ready"});
            zapr_warm_up();
        });
    }
    NSMutableData *buffer = [NSMutableData data];
    char chunk[16384];
    for (;;) {
        ssize_t count = recv(fd, chunk, sizeof(chunk), 0);
        if (count <= 0) break;
        @autoreleasepool {
            [buffer appendBytes:chunk length:(NSUInteger)count];
            for (;;) {
                const char *bytes = buffer.bytes;
                const char *newline = memchr(bytes, '\n', buffer.length);
                if (!newline) break;
                NSUInteger length = (NSUInteger)(newline - bytes);
                NSData *line = [buffer subdataWithRange:NSMakeRange(0, length)];
                [buffer replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
                NSDictionary *message = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
                if (![message isKindOfClass:NSDictionary.class]) continue;
                NSString *type = message[@"t"];
                if ([type isEqualToString:@"patch"]) {
                    zapr_handle_patch(message);
                } else if ([type isEqualToString:@"ping"]) {
                    zapr_send(@{@"t": @"pong"});
                }
            }
        }
    }
    g_socket = -1;
    close(fd);
    return NULL;
}

// MARK: - Other hot reloaders

/// Whether a bundle is the in-app half of InjectionIII or InjectionNext.
static BOOL zapr_is_injection_bundle(NSBundle *bundle) {
    NSString *path = bundle.bundlePath;
    return [path containsString:@"/InjectionNext.app/"] || [path containsString:@"/InjectionIII.app/"]
        || [path.lastPathComponent hasSuffix:@"Injection.bundle"];
}

static void zapr_note_injection_skipped(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fprintf(stderr, "zapr: InjectionNext was not loaded into this run. zapr reloads the app, and posts the notification InjectionNext would.\n");
    });
}

static BOOL (*zapr_original_bundle_load)(NSBundle *, SEL);
static BOOL (*zapr_original_bundle_load_error)(NSBundle *, SEL, NSError **);

static BOOL zapr_bundle_load(NSBundle *self, SEL command) {
    if (zapr_is_injection_bundle(self)) {
        zapr_note_injection_skipped();
        return YES; // The app goes on as if it loaded, and so sets up its reload observer.
    }
    return zapr_original_bundle_load(self, command);
}

static BOOL zapr_bundle_load_error(NSBundle *self, SEL command, NSError **error) {
    if (zapr_is_injection_bundle(self)) {
        zapr_note_injection_skipped();
        return YES;
    }
    return zapr_original_bundle_load_error(self, command, error);
}

/// Two hot reloaders in one process would both replace the same functions. An app that is set
/// up for InjectionIII or InjectionNext loads their bundle at launch; while zapr drives the
/// app, that load is skipped. The app needs no change for this.
static void zapr_keep_other_reloaders_out(void) {
    if (getenv("ZAPR_ALLOW_INJECTION")) return;
    Method load = class_getInstanceMethod(NSBundle.class, @selector(load));
    Method loadError = class_getInstanceMethod(NSBundle.class, @selector(loadAndReturnError:));
    if (load) zapr_original_bundle_load = (BOOL (*)(NSBundle *, SEL))method_setImplementation(load, (IMP)zapr_bundle_load);
    if (loadError) zapr_original_bundle_load_error = (BOOL (*)(NSBundle *, SEL, NSError **))method_setImplementation(loadError, (IMP)zapr_bundle_load_error);
}

/// Starts the runtime. `zapr run` sets `ZAPR_PORT`; with no port the library does nothing.
__attribute__((constructor)) static void zapr_start(void) {
#if !TARGET_OS_SIMULATOR
    // The runtime loads code that the tool names. That belongs in a simulator and nowhere
    // else, so a copy that was linked into a build for a device or a Mac never starts.
    return;
#endif
    const char *port = getenv("ZAPR_PORT");
    if (!port || !*port) return;
    g_verbose = getenv("ZAPR_VERBOSE") != NULL;

    char executable[PATH_MAX];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) == 0) {
        char resolved[PATH_MAX];
        const char *path = realpath(executable, resolved) ? resolved : executable;
        const char *slash = strrchr(path, '/');
        if (slash) {
            size_t length = (size_t)(slash - path);
            memcpy(g_bundleDirectory, path, length);
            g_bundleDirectory[length] = 0;
        }
    }
    zapr_keep_other_reloaders_out();
    const char *extra = getenv("ZAPR_IMAGE_DIRS");
    if (extra && *extra) g_extraImageDirectories = [@(extra) componentsSeparatedByString:@":"];

    pthread_t thread;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_create(&thread, &attributes, zapr_connection_thread, NULL);
    pthread_attr_destroy(&attributes);
}
