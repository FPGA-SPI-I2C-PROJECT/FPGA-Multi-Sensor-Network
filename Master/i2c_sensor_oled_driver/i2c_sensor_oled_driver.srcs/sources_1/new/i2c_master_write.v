`timescale 1ns / 1ps
// SSD1306 I2C writer for Basys3. SDA carries the bit, SCL tells the OLED
// when to read it. A tick lasts 10 ns with the default 100 MHz system clock.
module i2c_master_write #(
    parameter integer CLK_HZ = 100_000_000,
    parameter integer I2C_HZ = 250_000,           // Requested upper limit for SCL.
    parameter integer TIMEOUT_MS = 250,
    parameter integer MODE = 0,                  // 0: auto, 1: Standard, 2: Fast.
    parameter integer ALLOW_SLOWER = 1,          // Allow the mode limit and timing budget to slow the bus.
    parameter integer MAX_WRITE_BYTES = 2047,    // Preserve the existing 11-bit length.
    parameter integer BYTE_DATA_SETTLE_TICKS = 5, // Supports the OLED's 4-tick pipeline.
    // A larger minimum in the attached device or board data can be entered here.
    parameter integer SCL_LOW_MIN_NS = 0,
    parameter integer SCL_HIGH_MIN_NS = 0,
    parameter integer START_HOLD_MIN_NS = 0,
    parameter integer STOP_SETUP_MIN_NS = 0,
    parameter integer DATA_SETUP_MIN_NS = 0,
    parameter integer DATA_HOLD_MIN_NS = 0,
    parameter integer BUS_FREE_MIN_NS = 0,
    parameter integer EXTRA_MARGIN_NS = 0,
    parameter integer DATA_VALID_MAX_NS = 0,     // 0 uses the mode maximum.
    parameter integer ACK_VALID_MAX_NS = 0,      // 0 uses the mode maximum.
    // From an FPGA output command to valid voltage at the receiver. These
    // are provisional board budgets. Enter verified bounds for the real bus.
    parameter integer SDA_RISE_BOUND_NS = 350,
    parameter integer SDA_FALL_BOUND_NS = 200,
    parameter integer SCL_RISE_BOUND_NS = 350,
    parameter integer SCL_FALL_BOUND_NS = 200,
    parameter integer BUS_RISE_MEASURED_NS = 0, // 30% to 70%, 0 if unmeasured.
    parameter integer BUS_FALL_MEASURED_NS = 0,
    parameter integer CHECK_BYTE_VALID = 0      // Enable for a source that may run out of data.
)(
    input wire clk, reset, start,
    input wire [6:0] address,
    input wire [10:0] length,
    input wire [7:0] byte_data,
    output reg [10:0] byte_index,
    output reg busy, done, nack, timeout_error,
    inout wire sda, scl,
    output reg timing_violation,                 // Configuration rejected before START.
    output reg [3:0] error_code, error_state,
    output reg [10:0] error_byte_index,
    input wire byte_valid,                       // Only sampled when CHECK_BYTE_VALID is set.
    output reg [3:0] error_bit_index,             // 7..0 for data, 8 for ACK.
    output reg [1:0] error_lines,                 // {SCL, SDA} at the first error.
    output reg cleanup_timeout                   // An earlier error was followed by a timeout.
);
    function [63:0] maximum;
        input [63:0] a, b;
        begin maximum = a > b ? a : b; end
    endfunction

    function [63:0] nonnegative;
        input integer value;
        begin nonnegative = value > 0 ? value : 0; end
    endfunction

    function [63:0] ticks;
        input [63:0] ns;
        begin ticks = (ns * CLK_HZ + 999_999_999) / 1_000_000_000; end
    endfunction

    function integer tighten_max;
        input integer mode_max, requested_max;
        begin
            tighten_max = requested_max > 0 && requested_max < mode_max ?
                requested_max : mode_max;
        end
    endfunction

    // NXP UM10204 Table 11 and SSD1306 Rev. 1.1, Table 13-6.
    // SSD1306 limits SCL to 400 kHz and requires 300 ns of SDAIN hold.
    localparam FAST = MODE == 2 || (MODE == 0 && I2C_HZ > 100_000);
    localparam integer RATE_LIMIT = FAST ? 400_000 : 100_000;
    localparam integer RATE_HZ = I2C_HZ > RATE_LIMIT ? RATE_LIMIT : I2C_HZ;
    localparam integer SAFE_RATE_HZ = RATE_HZ > 0 ? RATE_HZ : 1;
    localparam [63:0] PERIOD_REQUEST = (64'd0 + CLK_HZ + SAFE_RATE_HZ - 1) / SAFE_RATE_HZ;
    localparam [63:0] LOW_NS = maximum(FAST ? 1300 : 4700, nonnegative(SCL_LOW_MIN_NS));
    localparam [63:0] HIGH_NS = maximum(FAST ? 600 : 4000, nonnegative(SCL_HIGH_MIN_NS));
    localparam [63:0] HOLD_NS = maximum(300, nonnegative(DATA_HOLD_MIN_NS));
    localparam [63:0] SETUP_NS = maximum(FAST ? 100 : 250, nonnegative(DATA_SETUP_MIN_NS));
    localparam [63:0] MARGIN_NS = nonnegative(EXTRA_MARGIN_NS);
    localparam integer DATA_VALID_NS = tighten_max(FAST ? 900 : 3450, DATA_VALID_MAX_NS);
    localparam integer ACK_VALID_NS = tighten_max(FAST ? 900 : 3450, ACK_VALID_MAX_NS);
    localparam [63:0] SDA_VALID_NS = maximum(nonnegative(SDA_RISE_BOUND_NS), nonnegative(SDA_FALL_BOUND_NS));
    localparam [63:0] SCL_FALL_NS = nonnegative(SCL_FALL_BOUND_NS);

    // In Fast-mode, require consecutive samples spanning at least 50 ns.
    localparam integer FILTER_SAMPLES = FAST ? ticks(50) + 1 : 1;
    localparam [63:0] SCL_RISE = ticks(nonnegative(SCL_RISE_BOUND_NS));
    localparam [63:0] HIGH_DETECT = SCL_RISE + FILTER_SAMPLES + 3;
    // Budget the fall before counting Hold, and allow byte_data to settle.
    localparam [63:0] HOLD = maximum(nonnegative(BYTE_DATA_SETTLE_TICKS),
        ticks(SCL_FALL_NS + HOLD_NS + MARGIN_NS));
    localparam [63:0] SETUP = maximum(1, ticks(SDA_VALID_NS + SETUP_NS + MARGIN_NS));
    localparam [63:0] LOW = maximum(ticks(SCL_FALL_NS + LOW_NS + MARGIN_NS),
        maximum(HOLD + SETUP, ticks(SCL_FALL_NS + ACK_VALID_NS + SETUP_NS + MARGIN_NS)));
    localparam [63:0] PERIOD_MIN = LOW + HIGH_DETECT + maximum(1, ticks(HIGH_NS + MARGIN_NS));
    // The next SCL edge may rise faster than the previous one. Leave room
    // for that difference so the time between pin edges meets the target.
    localparam [63:0] PERIOD = maximum(PERIOD_REQUEST + SCL_RISE, PERIOD_MIN);
    localparam [63:0] HIGH = PERIOD - LOW - HIGH_DETECT;
    localparam [63:0] START_HOLD = maximum(1, ticks(nonnegative(SDA_FALL_BOUND_NS) +
        maximum(FAST ? 600 : 4000, nonnegative(START_HOLD_MIN_NS)) + MARGIN_NS));
    localparam [63:0] STOP_SETUP = maximum(1,
        ticks(maximum(FAST ? 600 : 4000, nonnegative(STOP_SETUP_MIN_NS)) + MARGIN_NS));
    localparam [63:0] FREE = maximum(1, ticks(maximum(FAST ? 1300 : 4700, nonnegative(BUS_FREE_MIN_NS)) +
        maximum(nonnegative(SDA_RISE_BOUND_NS), nonnegative(SCL_RISE_BOUND_NS)) + MARGIN_NS));
    localparam [63:0] LIMIT = maximum(1, (64'd1 * CLK_HZ * TIMEOUT_MS + 999) / 1000);
    localparam integer TIMER_W = $clog2(maximum(maximum(PERIOD, START_HOLD),
        maximum(STOP_SETUP + HIGH_DETECT, FREE)) + 1);
    localparam integer WATCHDOG_W = LIMIT > 1 ? $clog2(LIMIT) : 1;

    localparam VALID_CONFIG = CLK_HZ > 0 && I2C_HZ > 0 && TIMEOUT_MS > 0 &&
        MODE >= 0 && MODE <= 2 && MAX_WRITE_BYTES > 0 && MAX_WRITE_BYTES <= 2047 &&
        BYTE_DATA_SETTLE_TICKS > 0 &&
        SCL_LOW_MIN_NS >= 0 && SCL_HIGH_MIN_NS >= 0 && START_HOLD_MIN_NS >= 0 &&
        STOP_SETUP_MIN_NS >= 0 && DATA_SETUP_MIN_NS >= 0 && DATA_HOLD_MIN_NS >= 0 &&
        BUS_FREE_MIN_NS >= 0 && EXTRA_MARGIN_NS >= 0 && DATA_VALID_MAX_NS >= 0 &&
        ACK_VALID_MAX_NS >= 0 && SDA_RISE_BOUND_NS >= 0 && SDA_FALL_BOUND_NS >= 0 &&
        SCL_RISE_BOUND_NS >= 0 && SCL_FALL_BOUND_NS >= 0 &&
        BUS_RISE_MEASURED_NS >= 0 && BUS_RISE_MEASURED_NS <= 300 &&
        BUS_FALL_MEASURED_NS >= 0 && BUS_FALL_MEASURED_NS <= 300 &&
        // Check the latest time we can make a data bit valid at the pin.
        HOLD + ticks(SDA_VALID_NS) <= (64'd1 * DATA_VALID_NS * CLK_HZ) / 1_000_000_000 &&
        (ALLOW_SLOWER != 0 || (I2C_HZ <= RATE_LIMIT && PERIOD_REQUEST + SCL_RISE >= PERIOD_MIN));

    localparam [3:0] IDLE=0, BUS_FREE=1, START_WAIT=2, BIT_HOLD=3, BIT_SETUP=4,
        WAIT_HIGH=5, BIT_HIGH=6, STOP_WAIT=7, STOP_FREE=8;
    localparam [3:0] ERR_NONE=0, ERR_TIMING=1, ERR_LENGTH=2, ERR_ADDRESS_NACK=3,
        ERR_DATA_NACK=4, ERR_SCL_TIMEOUT=5, ERR_BUS_BUSY=6, ERR_TIMEOUT=7,
        ERR_BUS_CONDITION=8, ERR_UNDERRUN=9;

    reg [3:0] state;
    reg [TIMER_W-1:0] remaining;
    reg [WATCHDOG_W-1:0] watchdog;
    reg sda_low, scl_low;
    reg [7:0] shift;
    reg [2:0] bit_index;
    reg [10:0] count;
    reg address_byte, ack_slot, load_next, stopping, stretched;
    (* ASYNC_REG = "TRUE" *) reg [1:0] sda_sync, scl_sync;
    reg [FILTER_SAMPLES-1:0] sda_samples, scl_samples;
    reg sda_in, scl_in, sda_previous, scl_previous;
    // In these phases the Master expects SDA to stay fixed. Its own START
    // and STOP take place in other states.
    wire unexpected_sda_edge = (state == WAIT_HIGH || state == BIT_HIGH || state == STOP_WAIT) &&
        scl_in && scl_previous && sda_in != sda_previous;

    wire [3:0] timeout_code = (state == WAIT_HIGH && !scl_in) ? ERR_SCL_TIMEOUT :
        ((state == BUS_FREE || state == STOP_FREE) && (!sda_in || !scl_in)) ? ERR_BUS_BUSY :
        ERR_TIMEOUT;

    // Open drain: drive a zero, or let the pull-up bring the wire high.
    assign sda = sda_low ? 1'b0 : 1'bz;
    assign scl = scl_low ? 1'b0 : 1'bz;

    always @(posedge clk) begin
        if (reset) begin
            sda_sync <= 0; scl_sync <= 0;
            sda_samples <= 0; scl_samples <= 0;
            sda_in <= 0; scl_in <= 0;
            sda_previous <= 0; scl_previous <= 0;
        end else begin
            sda_sync <= {sda_sync[0], sda};
            scl_sync <= {scl_sync[0], scl};
            sda_samples <= (sda_samples << 1) | sda_sync[1];
            scl_samples <= (scl_samples << 1) | scl_sync[1];
            if (&sda_samples) sda_in <= 1;
            else if (~|sda_samples) sda_in <= 0;
            if (&scl_samples) scl_in <= 1;
            else if (~|scl_samples) scl_in <= 0;
            sda_previous <= sda_in;
            scl_previous <= scl_in;
        end
    end

    // The byte index is zero-based. Address errors can be identified by
    // their code. Keep the first snapshot if STOP later fails as well.
    task record_error;
        input [3:0] code;
        begin
            if (error_code == ERR_NONE) begin
                error_code <= code;
                error_state <= state;
                error_byte_index <= byte_index;
                error_bit_index <= ack_slot ? 4'd8 : {1'b0, bit_index};
                error_lines <= {scl_in, sda_in};
            end
        end
    endtask

    always @(posedge clk) begin
        if (reset) begin
            state <= IDLE; remaining <= 0; watchdog <= 0;
            sda_low <= 0; scl_low <= 0;
            busy <= 0; done <= 0; nack <= 0; timeout_error <= 0; timing_violation <= 0;
            error_code <= ERR_NONE; error_state <= IDLE; error_byte_index <= 0;
            error_bit_index <= 0; error_lines <= 0; cleanup_timeout <= 0;
            byte_index <= 0; count <= 0; shift <= 0; bit_index <= 7;
            address_byte <= 0; ack_slot <= 0; load_next <= 0; stopping <= 0; stretched <= 0;
        end else begin
            done <= 0; // A completion pulse, including failed requests.
            if (!busy) begin
                if (start) begin
                    nack <= 0; timeout_error <= 0; timing_violation <= 0;
                    error_code <= ERR_NONE; error_state <= IDLE; error_byte_index <= 0;
                    error_bit_index <= 0; error_lines <= 0; cleanup_timeout <= 0;
                    byte_index <= 0;
                    if (!VALID_CONFIG || length > MAX_WRITE_BYTES) begin
                        timing_violation <= !VALID_CONFIG;
                        error_code <= !VALID_CONFIG ? ERR_TIMING : ERR_LENGTH;
                        done <= 1;
                    end else begin
                        shift <= {address, 1'b0}; // Append the write bit to the address.
                        count <= length; bit_index <= 7;
                        address_byte <= 1; ack_slot <= 0; load_next <= 0; stopping <= 0;
                        watchdog <= 0; remaining <= FREE; busy <= 1; state <= BUS_FREE;
                    end
                end
            end else if (watchdog == LIMIT-1) begin
                // A stuck line can prevent STOP. Release both outputs.
                sda_low <= 0; scl_low <= 0;
                busy <= 0; done <= 1; timeout_error <= 1;
                if (error_code != ERR_NONE) cleanup_timeout <= 1;
                record_error(timeout_code);
                state <= IDLE;
            end else if (unexpected_sda_edge) begin
                // A START or STOP we did not request was seen mid-transfer.
                // Let both lines go so that this Master does not add a STOP.
                record_error(ERR_BUS_CONDITION);
                sda_low <= 0; scl_low <= 0;
                busy <= 0; done <= 1;
                state <= IDLE;
            end else begin
                watchdog <= watchdog + 1'b1;
                if (remaining > 1) remaining <= remaining - 1'b1;
                case (state)
                    BUS_FREE, STOP_FREE: begin
                        if (!sda_in || !scl_in) remaining <= FREE;
                        else if (remaining == 1) begin
                            if (state == STOP_FREE) begin
                                busy <= 0; done <= 1; state <= IDLE;
                            end else begin
                                sda_low <= 1; // SDA falls while SCL is high: START.
                                remaining <= START_HOLD; state <= START_WAIT;
                            end
                        end
                    end
                    START_WAIT: if (remaining == 1) begin
                        scl_low <= 1;
                        remaining <= HOLD; state <= BIT_HOLD;
                    end
                    BIT_HOLD: if (remaining == 1) begin
                        // SCL is low and the old bit has met its Hold time.
                        if (stopping) sda_low <= 1;
                        else if (ack_slot) sda_low <= 0; // Let the OLED answer.
                        else if (load_next) begin
                            load_next <= 0;
                            if (CHECK_BYTE_VALID != 0 && !byte_valid) begin
                                // End the packet before sending a fabricated byte.
                                record_error(ERR_UNDERRUN);
                                sda_low <= 1; stopping <= 1;
                            end else begin
                                shift <= byte_data; sda_low <= !byte_data[7];
                            end
                        end else sda_low <= !shift[bit_index];
                        remaining <= LOW - HOLD; state <= BIT_SETUP;
                    end
                    BIT_SETUP: if (remaining == 1) begin
                        // SDA has had time to settle and meet Setup. Let SCL rise.
                        scl_low <= 0; stretched <= 0;
                        remaining <= HIGH_DETECT; state <= WAIT_HIGH;
                    end
                    WAIT_HIGH: if (remaining == 1) begin
                        if (!scl_in) stretched <= 1;
                        else begin
                            // Preserve the pause before the next edge after a stretch.
                            remaining <= (stopping ? STOP_SETUP : HIGH) +
                                (stretched ? HIGH_DETECT : 0);
                            state <= stopping ? STOP_WAIT : BIT_HIGH;
                        end
                    end
                    BIT_HIGH: if (remaining == 1) begin
                        scl_low <= 1; remaining <= HOLD; state <= BIT_HOLD;
                        if (ack_slot) begin
                            ack_slot <= 0;
                            if (sda_in) begin
                                nack <= 1; stopping <= 1;
                                record_error(address_byte ? ERR_ADDRESS_NACK : ERR_DATA_NACK);
                            end else if (address_byte ? (count == 0) : (byte_index == count-1'b1)) begin
                                stopping <= 1;
                            end else begin
                                if (!address_byte) byte_index <= byte_index + 1'b1;
                                address_byte <= 0; bit_index <= 7; load_next <= 1;
                            end
                        end else if (bit_index == 0) ack_slot <= 1;
                        else bit_index <= bit_index - 1'b1;
                    end
                    STOP_WAIT: if (remaining == 1) begin
                        sda_low <= 0; // SDA rises while SCL is high: STOP.
                        remaining <= FREE; state <= STOP_FREE;
                    end
                    default: begin
                        sda_low <= 0; scl_low <= 0;
                        busy <= 0; done <= 1; state <= IDLE;
                        timing_violation <= 1;
                        record_error(ERR_TIMING);
                    end
                endcase
            end
        end
    end
endmodule
