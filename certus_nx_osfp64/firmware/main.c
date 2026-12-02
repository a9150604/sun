/* PicoRV32 management firmware. All fabric registers are aligned 32-bit MMIO. */
#include <stdint.h>

#define WORD(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define UART_STATUS WORD(0x01000000u)
#define UART_DATA   WORD(0x01000004u)
#define UART_CLOCK  WORD(0x01000008u)
#define BANK 0x02000000u
#define MB   0x03000000u
#define READY WORD(MB + 0xffcu)
#define SLOT(p,off) WORD(MB + ((uint32_t)(p) << 5) + (off))
#define MON(p,off)  WORD(MB + 0x800u + ((uint32_t)(p) << 4) + (off))
#define CTRL(p,off) WORD(BANK + 0x8000u + ((uint32_t)(p) << 6) + (off))
#define CACHE(p)    (BANK + ((uint32_t)(p) << 8))
#define STAGE(p)    (CACHE(p) + 0x4000u)
#define SCRATCH(p)  (BANK + 0x8028u + ((uint32_t)(p) << 6))
#define ENABLE      0x80000000u

enum { POLL_CFG, META=4, SEQ=8, POLL_STAT=12, DESC=16, CMD=20, FG_STAT=24, IDENT=28 };
enum { INDEX_READ, INDEX_WRITE, CURRENT_READ, POLL_SET, POLL_PAUSE, CACHE_READ, FLAGS_READ, FLAGS_CLEAR };
enum { OK, BAD_ARG, BUSY, NO_CACHE, BAD_CRC };
enum { FREE, SERIAL, DMA };
enum { PORTS=64, MAX_BYTES=128, PHYSICAL_BYTES=8 };
enum { IDLE_WIRE, SHADOW_READ, FOREGROUND };
/* Boot policy lives here. Hardware capacities are discovered through IDENT. */
enum { DEFAULT_POLL_START=0, DEFAULT_POLL_LENGTH=128 };
_Static_assert(DEFAULT_POLL_START >= 0 && DEFAULT_POLL_START < 128 &&
               DEFAULT_POLL_LENGTH >= 1 && DEFAULT_POLL_LENGTH <= 128,
               "boot polling policy must select a low-page range");

struct port {
    uint32_t caps, poll_config, acknowledged;
    uint8_t cursor, chunk, wire, discard;
};

struct job {
    uint32_t request, write_completed_at;
    uint8_t owner, op, offset, len, cursor;
};
static struct job jobs[PORTS];
static struct port ports[PORTS];
static uint32_t hz, write_wait;
static unsigned fitted;
static inline uint32_t cycles(void) {
    uint32_t now;
    __asm__ volatile ("rdcycle %0" : "=r"(now));
    return now;
}

static uint8_t crc8(uint8_t crc, uint8_t b) {
    crc ^= b;
    for (unsigned i = 0; i < 8; ++i)
        crc = (uint8_t)((crc << 1) ^ ((crc & 128u) ? 7u : 0u));
    return crc;
}

/* Serial requests use stop-and-wait. RX continues between round-robin jobs. */
static struct {
    enum { SYNC, HEADER, PAYLOAD, CHECK, WAIT_JOB, TRANSMIT } state;
    uint8_t header[4], data[MAX_BYTES], tx[4 + MAX_BYTES];
    unsigned count, tx_size;
    uint8_t crc;
    uint32_t last_byte;
} serial;

static void reply(unsigned status, unsigned len) {
    uint8_t c = crc8(crc8(0, status), len);
    serial.tx[0] = 0x5a;
    serial.tx[1] = status;
    serial.tx[2] = len;
    for (unsigned i = 0; i < len; ++i) {
        serial.tx[3 + i] = serial.data[i];
        c = crc8(c, serial.data[i]);
    }
    serial.tx[3 + len] = c;
    serial.count = 0;
    serial.tx_size = 4 + len;
    serial.state = TRANSMIT;
}

static void read_bytes(uint32_t addr, unsigned len, uint8_t *dst) {
    uint32_t word = 0;
    for (unsigned i = 0; i < len; ++i, ++addr) {
        if (!i || !(addr & 3u)) word = WORD(addr & ~3u);
        dst[i] = word >> ((addr & 3u) << 3);
    }
}

/* Write bytes with zero fill in unused lanes. The destination is staging RAM
 * or a W1C CSR (a zero in any unselected lane preserves the sticky flags). */
static void write_words(uint32_t addr, const uint8_t *src, unsigned len) {
    while (len) {
        uint32_t word = 0;
        unsigned lane = addr & 3u;
        uint32_t aligned = addr & ~3u;
        while (lane < 4 && len) {
            word |= (uint32_t)*src++ << (lane++ << 3);
            --len;
            ++addr;
        }
        WORD(aligned) = word;
    }
}

static void finish(unsigned p, unsigned status) {
    struct job *j = &jobs[p];
    if (j->owner == DMA) {
        SLOT(p,20) = status;
        SLOT(p,4) = j->request;
        ports[p].acknowledged = j->request;
    } else {
        unsigned len = 0;
        if (status == OK && (j->op == INDEX_READ || j->op == CURRENT_READ || j->op == FLAGS_READ))
            len = j->len;
        reply(status, len);
    }
    j->owner = FREE;
}

/* Returns BUSY when a fresh publication races the serial copy. */
static void reply_cache(unsigned p, unsigned off, unsigned len) {
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        uint32_t seq = CTRL(p,SEQ), meta = CTRL(p,META);
        unsigned start = meta & 255u, count = (meta >> 8) & 511u;
        if (!(meta & ENABLE) || off < start || off + len > start + count) {
            reply(NO_CACHE, 0);
            return;
        }
        read_bytes(CACHE(p) + off - start, len, serial.data);
        if (CTRL(p,SEQ) == seq) {
            reply(OK, len);
            return;
        }
    }
    reply(BUSY, 0);
}

static unsigned valid_args(unsigned p, unsigned op, unsigned off, unsigned len,
                           unsigned owner) {
    if (p >= PORTS || !ports[p].caps || off > 255u) return 0;
    if (op == POLL_PAUSE) return !off && !len;
    if (!len || len > MAX_BYTES) return 0;
    if (op == POLL_SET || op == CACHE_READ)
        return (op != CACHE_READ || owner == SERIAL) &&
               len <= (ports[p].caps & 65535u) && off + len <= 128;
    if (len > (ports[p].caps >> 16)) return 0;
    if (op == FLAGS_READ || op == FLAGS_CLEAR) return off >= 8u && off + len <= 14u;
    if (op == CURRENT_READ) return off == 0;
    if (op != INDEX_WRITE && op != INDEX_READ) return 0;
    /* Never cross a CMIS lower/upper memory boundary in one indexed burst. */
    return off + len <= ((off < 128u) ? 128u : 256u);
}

static void reject(unsigned owner, unsigned p, uint32_t req, unsigned status) {
    if (owner == SERIAL) {
        reply(status, 0);
    } else {
        SLOT(p,20) = status;
        SLOT(p,4) = req;
        ports[p].acknowledged = req;
    }
}

static void submit(unsigned owner, unsigned p, unsigned op, unsigned off,
                   unsigned len, uint32_t req) {
    if (!valid_args(p, op, off, len, owner)) {
        reject(owner, p, req, BAD_ARG);
        return;
    }
    if (jobs[p].owner != FREE) {
        reject(owner, p, req, BUSY);
        return;
    }
    if (op == CACHE_READ) {
        reply_cache(p, off, len);
        return;
    }
    struct job *j = &jobs[p];
    j->owner = owner;
    j->op = op;
    j->len = len;
    j->offset = off;
    j->cursor = 0;
    j->request = req;
    if (owner == SERIAL) serial.state = WAIT_JOB;
    if (op == FLAGS_READ || op == FLAGS_CLEAR) {
        uint8_t flags[6];
        uint32_t addr = BANK + 0x8020u + (p << 6) + (off - 8u);
        if (op == FLAGS_READ) {
            if (owner == SERIAL) read_bytes(addr, len, serial.data);
            else {
                read_bytes(addr, len, flags);
                write_words(STAGE(p), flags, len);
            }
        } else if (owner == SERIAL) {
            write_words(addr, serial.data, len);
        } else {
            read_bytes(STAGE(p), len, flags);
            write_words(addr, flags, len);
        }
        finish(p, OK);
    } else {
        struct port *lane = &ports[p];
        if (op == POLL_SET || op == POLL_PAUSE) {
            uint32_t config = op == POLL_SET ? ENABLE | (len << 8) | off
                                             : lane->poll_config & ~ENABLE;
            CTRL(p,POLL_CFG) = config;
            if (CTRL(p,POLL_CFG) != config) {
                finish(p, BAD_ARG);
                return;
            }
            lane->poll_config = config;
        }
        /* This logical job takes priority at the next STOP. An already
         * written prefix is overwritten from cursor zero on the next scan. */
        lane->cursor = 0;
        lane->discard = lane->wire == SHADOW_READ;
        if (op == POLL_SET) finish(p, OK);
    }
}

static void check_mailbox(unsigned p) {
    uint32_t req = SLOT(p,0);
    if (req != ports[p].acknowledged)
        submit(DMA, p, SLOT(p,8), SLOT(p,12), SLOT(p,16), req);
}

/* Issue exactly one wire transaction. Buffer offsets are relative to the
 * unpublished cache bank or the port's staging RAM. No RTL timer or pending
 * policy can launch a second transaction without another CPU command. */
static void issue(unsigned p, unsigned wire, unsigned op, unsigned offset,
                  unsigned cursor, unsigned remaining) {
    unsigned chunk = remaining > PHYSICAL_BYTES ? PHYSICAL_BYTES : remaining;
    struct port *lane = &ports[p];
    lane->chunk = chunk;
    lane->wire = wire;
    unsigned route = wire == SHADOW_READ ? 4u : 0u;
    if (wire == FOREGROUND && jobs[p].owner == SERIAL) {
        /* Only one UART request can be outstanding. Its private 8-byte
         * scratch is separate from host staging, including between chunks. */
        if (op == INDEX_WRITE) write_words(SCRATCH(p), serial.data + cursor, chunk);
        route = 8u;
        cursor = 0;
    }
    CTRL(p,DESC) = (cursor << 24) | (chunk << 16) | (offset << 8) | route | op;
    CTRL(p,CMD) = 1;
}

/* Return 1 while the requested transaction is in progress. For a shadow
 * read, only its issuing firmware context may advance the cursor or publish. */
static unsigned reap(unsigned p) {
    struct port *lane = &ports[p];
    struct job *j = &jobs[p];
    uint32_t status = CTRL(p,FG_STAT);
    if (status & 1u) return 1;
    unsigned wire = lane->wire;
    lane->wire = IDLE_WIRE;
    unsigned error = (status >> 4) & 15u;
    if (!(status & 2u) || (status & 4u)) {
        CTRL(p,FG_STAT) = 4;
        error = 3;
    }
    if (wire == SHADOW_READ) {
        if (lane->discard || error) {
            lane->cursor = 0;
            lane->discard = 0;
        } else {
            lane->cursor += lane->chunk;
            if (lane->cursor == ((lane->poll_config >> 8) & 511u)) {
                /* The hardware atomically flips banks and increments SEQ.
                 * The preceding complete set of successful reads is the
                 * software decision to publish this exact range. */
                CTRL(p,META) = lane->poll_config;
                lane->cursor = 0;
            }
        }
    } else if (error) {
        /* Only the first address NACK guarantees NO data was accepted.
         * Retry only a continuation write, within tWRITENV of the preceding
         * successful chunk. Data-phase failures and standalone commands
         * return an error to their owner without replaying side effects. */
        if (error == 5 && j->op == INDEX_WRITE && j->cursor &&
            cycles() - j->write_completed_at < write_wait)
            return 0;
        finish(p, 16u | (error == 5 ? 1u : error));
    } else {
        if (j->owner == SERIAL && (j->op == INDEX_READ || j->op == CURRENT_READ))
            read_bytes(SCRATCH(p), lane->chunk, serial.data + j->cursor);
        j->cursor += lane->chunk;
        if (j->cursor == j->len) finish(p, OK);
        else if (j->op == INDEX_WRITE) j->write_completed_at = cycles();
    }
    return 0;
}

static void service_port(unsigned p) {
    struct port *lane = &ports[p];
    struct job *j = &jobs[p];
    /* Observe newly posted work before deciding to publish or continue a
     * shadow scan. Other ports progress while this port is on the wire. */
    if (j->owner == FREE) check_mailbox(p);
    if (lane->wire != IDLE_WIRE && reap(p)) return;
    if (j->owner != FREE) {
        if (j->op == POLL_PAUSE) {
            finish(p, OK);
        } else {
            unsigned off = j->op == CURRENT_READ ? 0 : j->offset + j->cursor;
            issue(p, FOREGROUND, j->op, off, j->cursor, j->len - j->cursor);
        }
    } else if (lane->poll_config & ENABLE) {
        unsigned start = lane->poll_config & 255u;
        unsigned length = (lane->poll_config >> 8) & 511u;
        issue(p, SHADOW_READ, INDEX_READ, start + lane->cursor, lane->cursor,
              length - lane->cursor);
    }
}

static void service_serial(void) {
    unsigned status = UART_STATUS;
    if (serial.state == TRANSMIT) {
        if (status & 2u) {
            UART_DATA = serial.tx[serial.count++];
            if (serial.count == serial.tx_size) serial.state = SYNC;
        }
        return;
    }
    if (serial.state == WAIT_JOB) return;
    if (serial.state != SYNC && (cycles() - serial.last_byte) >= (hz >> 1))
        serial.state = SYNC;
    if (!(status & 1u)) return;
    uint8_t b = UART_DATA;
    serial.last_byte = cycles();
    switch (serial.state) {
    case SYNC:
        if (b == 0xa5) {
            serial.count = serial.crc = 0;
            serial.state = HEADER;
        }
        break;
    case HEADER:
        serial.header[serial.count++] = b;
        serial.crc = crc8(serial.crc, b);
        if (serial.count == 4) {
            serial.count = 0;
            unsigned op = serial.header[0];
            serial.state = (op == INDEX_WRITE || op == FLAGS_CLEAR) && b ? PAYLOAD : CHECK;
        }
        break;
    case PAYLOAD:
        if (serial.count < MAX_BYTES) serial.data[serial.count] = b;
        serial.crc = crc8(serial.crc, b);
        if (++serial.count == serial.header[3]) serial.state = CHECK;
        break;
    case CHECK:
        if (b == serial.crc) {
            submit(SERIAL, serial.header[1], serial.header[0], serial.header[2],
                   serial.header[3], 0);
        } else reply(BAD_CRC, 0);
        break;
    default: break;
    }
}

/* Once a second, sample the latest complete low-page image for each port.
 * Copy one word per loop to bound UART service latency. Publish to the mailbox
 * only after a second SEQ read confirms every word came from one generation. */
static void monitor(void) {
    static enum { IDLE, SELECT_PORT, COPY, PUBLISH } state;
    static unsigned p, index, nwords, retries;
    static uint32_t last_run, seq, meta, buf[MAX_BYTES / 4];
    uint32_t data_addr;
    switch (state) {
    case IDLE:
        if (cycles() - last_run < hz) break;
        last_run = cycles();
        p = 0;
        retries = 0;
        state = SELECT_PORT;
        break;
    case SELECT_PORT:
        if (p == PORTS) { state = IDLE; break; }
        if (!ports[p].caps) { ++p; break; }
        seq = CTRL(p,SEQ);
        meta = CTRL(p,META);
        nwords = (((meta >> 8) & 511u) + 3u) >> 2;
        index = 0;
        if (!(meta & ENABLE) || nwords > MAX_BYTES/4) {
            MON(p,0)++;
            MON(p,4) = 0;
            MON(p,8) = seq;
            MON(p,12) = CTRL(p,POLL_STAT);
            MON(p,0)++;
            retries = 0;
            ++p;
        } else state = COPY;
        break;
    case COPY:
        if (index < nwords) {
            buf[index] = WORD(CACHE(p) + (index << 2));
            ++index;
        } else if (CTRL(p,SEQ) != seq || CTRL(p,META) != meta) {
            /* Bound retries so a fast-changing port cannot starve the rest. */
            if (++retries == 3) { ++p; retries = 0; }
            state = SELECT_PORT;
        } else {
            MON(p,0)++;
            index = 0;
            state = PUBLISH;
        }
        break;
    case PUBLISH:
        if (index < nwords) {
            data_addr = MB + 0x1000u + (p << 7) + (index << 2);
            WORD(data_addr) = buf[index++];
        } else {
            MON(p,4) = meta;
            MON(p,8) = seq;
            MON(p,12) = CTRL(p,POLL_STAT);
            MON(p,0)++;
            retries = 0;
            ++p;
            state = SELECT_PORT;
        }
        break;
    }
}

int main(void) {
    READY = 0;
    hz = UART_CLOCK;
    if (!hz) hz = 50000000u;
    write_wait = ((hz + 24u) / 25u) * 2u; /* 80 ms, round up */
    for (unsigned p = 0; p < PORTS; ++p) {
        SLOT(p,0) = SLOT(p,4) = SLOT(p,20) = 0;
        MON(p,0) = MON(p,4) = MON(p,8) = MON(p,12) = 0;
        struct port *lane = &ports[p];
        lane->caps = CTRL(p,IDENT);
        if (lane->caps) {
            fitted = p + 1;
            /* The reset CFG length advertises the fitted low-page limit. */
            unsigned capacity = (CTRL(p,POLL_CFG) >> 8) & 511u;
            unsigned count = DEFAULT_POLL_LENGTH;
            if (capacity < count) count = capacity;
            if (count > 128u - DEFAULT_POLL_START) count = 128u - DEFAULT_POLL_START;
            uint32_t config = ENABLE | (count << 8) | DEFAULT_POLL_START;
            CTRL(p,POLL_CFG) = config;
            if (CTRL(p,POLL_CFG) != config) {
                /* Custom start can exceed the synthesis-time POLL_TOP.
                 * Start at zero with the bounded length that fits this port. */
                config = ENABLE | (count << 8);
                CTRL(p,POLL_CFG) = config;
            }
            lane->poll_config = CTRL(p,POLL_CFG);
        }
    }
    READY = 0x4f534631u;
    unsigned p = 0, missing = fitted;
    for (;;) {
        service_serial();
        if (fitted) service_port(p);
        if (++p >= fitted) {
            p = 0;
            /* Reduced-port simulation or builds still reject absent slots. */
            if (fitted < PORTS) {
                check_mailbox(missing);
                if (++missing == PORTS) missing = fitted;
            }
        }
        monitor();
    }
}
