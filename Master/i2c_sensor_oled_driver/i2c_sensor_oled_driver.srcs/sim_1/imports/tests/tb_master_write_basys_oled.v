`timescale 1ns / 1ps
module tb_master_write_basys_oled;
    reg clk = 0;
    always #5 clk = ~clk; // Basys3: one 100 MHz tick every 10 ns.

    reg reset = 1, start = 0, measured_edge_start = 0;
    reg [10:0] length = 2;
    reg hold_sda = 0, hold_scl = 0, ack_low = 0, starve = 0;
    tri1 sda, scl, measured_edge_sda, measured_edge_scl;
    assign sda = (ack_low || hold_sda) ? 1'b0 : 1'bz;
    assign scl = hold_scl ? 1'b0 : 1'bz;

    wire [10:0] byte_index, error_byte_index;
    wire [7:0] byte_data = byte_index == 0 ? 8'h00 :
                          byte_index == 1 ? 8'hAF : 8'h55;
    wire byte_valid = !(starve && byte_index == 1);
    wire busy, done, nack, timeout_error, timing_violation, cleanup_timeout;
    wire [3:0] error_code, error_state, error_bit_index;
    wire [1:0] error_lines;
    wire edge_done, edge_timing_error;
    wire [3:0] edge_error_code;

    // A 1 ms watchdog and smaller maximum length keep fault tests short.
    i2c_master_write #(.MODE(2), .I2C_HZ(250_000), .TIMEOUT_MS(1),
        .MAX_WRITE_BYTES(32), .CHECK_BYTE_VALID(1)) dut (
        .clk(clk), .reset(reset), .start(start), .address(7'h3C),
        .length(length), .byte_data(byte_data), .byte_index(byte_index),
        .byte_valid(byte_valid), .busy(busy), .done(done), .nack(nack),
        .timeout_error(timeout_error), .sda(sda), .scl(scl),
        .timing_violation(timing_violation), .error_code(error_code),
        .error_state(error_state), .error_byte_index(error_byte_index),
        .error_bit_index(error_bit_index), .error_lines(error_lines),
        .cleanup_timeout(cleanup_timeout)
    );

    // Exercise the guard for an out-of-range reported scope measurement.
    // This is a digital regression. It does not measure analog edge time.
    i2c_master_write #(.MODE(2), .BUS_RISE_MEASURED_NS(301)) invalid_rise (
        .clk(clk), .reset(reset), .start(measured_edge_start), .address(7'h3C),
        .length(11'd0), .byte_data(8'h00), .byte_index(), .byte_valid(1'b1),
        .busy(), .done(edge_done), .nack(), .timeout_error(),
        .sda(measured_edge_sda), .scl(measured_edge_scl), .timing_violation(edge_timing_error),
        .error_code(edge_error_code), .error_state(), .error_byte_index(),
        .error_bit_index(), .error_lines(), .cleanup_timeout()
    );

    integer start_count = 0, stop_count = 0, bit_count = 0, rx_count = 0;
    integer nack_at = -1; // 0 is the address, 1 is the first payload byte.
    reg in_packet = 0, check_timing = 0, first_fall = 0;
    reg [7:0] rx_byte;
    reg [7:0] rx_bytes [0:32];
    time last_start = 0, last_stop = 0, last_fall = 0, last_rise = 0, last_sda = 0;
    reg [8*48-1:0] test_name;

    task check;
        input condition;
        input [8*96-1:0] message;
        begin
            if (condition !== 1'b1) begin
                $display("FAIL: %0s: %0s at %0t", test_name, message, $time);
                $finish;
            end
        end
    endtask

    // Decode START and STOP using actual sampled bus levels. SDA is stable
    // across each SCL High period, aside from these two conditions.
    always @(sda) if (!reset) begin
        if (scl === 1'b1 && sda === 1'b0) begin
            if (check_timing) begin
                check(!in_packet, "unexpected START");
                if (last_stop != 0) check($time-last_stop >= 1300, "Bus Free below 1300 ns");
            end
            in_packet = 1;
            start_count = start_count + 1;
            bit_count = 0;
            rx_count = 0;
            first_fall = 1;
            last_start = $time;
            last_rise = 0;
        end else if (scl === 1'b1 && sda === 1'b1 && in_packet) begin
            if (check_timing) check($time-last_rise >= 600, "STOP Setup below 600 ns");
            stop_count = stop_count + 1;
            last_stop = $time;
            in_packet = 0;
        end else if (check_timing && in_packet) begin
            check($time-last_fall >= 300, "SSD1306 input Hold below 300 ns");
        end
        last_sda = $time;
    end

    always @(negedge scl) if (in_packet) begin
        if (check_timing) begin
            if (first_fall) check($time-last_start >= 600, "START Hold below 600 ns");
            else check($time-last_rise >= 600, "SCL High below 600 ns");
        end
        first_fall = 0;
        last_fall = $time;
        // The SSD1306 model responds only in the ninth clock slot.
        if (bit_count == 8) begin
            #400; ack_low = (rx_count != nack_at);
        end else if (bit_count == 0) begin
            #400; ack_low = 0;
        end
    end

    always @(posedge scl) if (in_packet) begin
        if (check_timing) begin
            check($time-last_fall >= 1300, "SCL Low below 1300 ns");
            if (last_rise != 0) check($time-last_rise == 4350, "unexpected SCL period with the default bounds");
            check($time-last_sda >= 100, "SDA Setup below 100 ns");
        end
        last_rise = $time;
        if (bit_count < 8) begin
            rx_byte = {rx_byte[6:0], sda};
            bit_count = bit_count + 1;
        end else begin
            check(rx_count < 33, "received more bytes than expected");
            check(sda === (rx_count == nack_at), "incorrect ACK slot");
            rx_bytes[rx_count] = rx_byte;
            rx_count = rx_count + 1;
            bit_count = 0;
        end
    end

    task request_write;
        begin
            @(negedge clk); start = 1;
            @(negedge clk); start = 0;
        end
    endtask

    task expect_result;
        input [3:0] expected_code;
        begin
            wait (done === 1'b1);
            #1;
            if (error_code !== expected_code)
                $display("Expected code %0d; got %0d, state %0d, byte %0d, bit %0d",
                    expected_code, error_code, error_state, error_byte_index, error_bit_index);
            check(!busy && error_code == expected_code, "incorrect completion or error code");
            check(!cleanup_timeout, "unexpected cleanup timeout");
        end
    endtask

    task test_normal_write;
        begin
            test_name = "normal_write";
            check_timing = 1;
            request_write;
            expect_result(0);
            check(rx_count==3 && rx_bytes[0]===8'h78 && rx_bytes[1]===8'h00 &&
                  rx_bytes[2]===8'hAF, "address, control byte or Display ON command is wrong");
            check(start_count==1 && stop_count==1, "wrong START/STOP count");
        end
    endtask

    task test_address_nack;
        begin
            test_name = "address_nack";
            nack_at = 0;
            request_write;
            expect_result(3);
            check(nack && error_byte_index==0 && error_bit_index==8 &&
                  error_lines==2'b11, "missing address NACK diagnostics");
            check(rx_count==1 && rx_bytes[0]===8'h78 && stop_count==1, "address NACK must end in STOP");
        end
    endtask

    task test_data_nack;
        begin
            test_name = "data_nack";
            length = 3;
            nack_at = 2;
            request_write;
            expect_result(4);
            check(nack && error_byte_index==1 && error_bit_index==8,
                  "wrong NACK byte/bit index");
            check(rx_count==3 && rx_bytes[2]===8'hAF && stop_count==1, "data NACK must end in STOP");
        end
    endtask

    task test_sda_stuck;
        begin
            test_name = "sda_stuck";
            // Establish the stuck line before the DUT starts observing the
            // bus. Pulling SDA down with SCL High would otherwise be a START.
            reset = 1;
            hold_sda = 1;
            repeat (3) @(negedge clk);
            reset = 0;
            request_write;
            expect_result(6);
            check(timeout_error && start_count==0 && error_lines==2'b10,
                  "expected SDA Low and SCL High before START");
            hold_sda = 0;
            // Clear the external fault and try again without resetting the DUT.
            request_write;
            expect_result(0);
            check(!timeout_error && stop_count==1, "could not restart after SDA was released");
        end
    endtask

    task test_scl_stuck;
        begin
            test_name = "scl_stuck";
            hold_scl = 1;
            request_write;
            expect_result(6);
            check(timeout_error && start_count==0 && error_lines==2'b01,
                  "expected SCL Low and SDA High before START");
            hold_scl = 0;
            #1;
            check(scl===1'b1 && sda===1'b1, "Master did not release the lines");
        end
    endtask

    task test_clock_stretch;
        begin
            test_name = "clock_stretch";
            request_write;
            @(negedge scl); hold_scl = 1;
            #6000; hold_scl = 0;
            expect_result(0);
            check(stop_count==1 && !timeout_error, "short clock stretch prevented completion");
        end
    endtask

    task test_clock_stretch_timeout;
        begin
            test_name = "clock_stretch_timeout";
            request_write;
            @(negedge scl); hold_scl = 1;
            expect_result(5);
            check(timeout_error && !error_lines[1] && sda===1'b1, "SCL timeout diagnostic is wrong");
            hold_scl = 0;
            #1;
            check(scl===1'b1, "Master did not release SCL after the timeout");
        end
    endtask

    task test_bus_error;
        begin
            test_name = "unexpected_start";
            request_write;
            repeat (2) @(posedge scl); // Address bit 6 is a 1 and leaves SDA released.
            #200; hold_sda = 1; // Force a falling SDA while SCL is High.
            expect_result(8);
            check(error_bit_index==6 && error_lines==2'b10 && stop_count==0,
                  "unexpected START was not captured in the right bit");
            hold_sda = 0;
        end
    endtask

    task test_bus_error_stop;
        begin
            test_name = "unexpected_stop";
            request_write;
            @(negedge scl);
            // Hold SDA Low through a bit that should be High, then release
            // it well inside that SCL High period to create a STOP.
            wait (bit_count==1); @(negedge scl);
            hold_sda = 1;
            @(posedge scl);
            #200; hold_sda = 0;
            expect_result(8);
            check(error_bit_index==6 && error_lines==2'b11 && stop_count==1,
                  "unexpected STOP was not captured in the right bit");
        end
    endtask

    task test_underrun;
        begin
            test_name = "underrun";
            starve = 1;
            request_write;
            expect_result(9);
            check(error_byte_index==1 && error_bit_index==7, "wrong underrun location");
            check(rx_count==2 && stop_count==1, "underrun sent an extra byte or missed STOP");
        end
    endtask

    task test_length_error;
        begin
            test_name = "length_error";
            length = 33;
            request_write;
            expect_result(2);
            check(start_count==0 && scl===1'b1 && sda===1'b1, "invalid length toggled the bus");
        end
    endtask

    task test_measured_rise_error;
        begin
            test_name = "measured_rise_error";
            @(negedge clk); measured_edge_start = 1;
            @(negedge clk); measured_edge_start = 0;
            check(edge_done && edge_timing_error && edge_error_code==1,
                  "301 ns input should trigger the preflight timing error");
            check(measured_edge_scl===1'b1 && measured_edge_sda===1'b1,
                  "invalid rise-time setting toggled the bus");
        end
    endtask

    task test_transaction_timeout;
        begin
            test_name = "transaction_timeout";
            length = 32; // At 250 kHz this frame takes longer than the 1 ms test limit.
            request_write;
            expect_result(7);
            check(timeout_error && rx_count>1 && scl===1'b1 && sda===1'b1,
                  "transaction timeout did not release the bus");
        end
    endtask

    initial begin
        test_name = "no test selected";
        repeat (20) @(negedge clk);
        reset = 0;

        // Select one call, then recompile and start a fresh simulation.
        test_normal_write();
        // test_address_nack();
        // test_data_nack();
        // test_sda_stuck();
        // test_scl_stuck();
        // test_clock_stretch();
        // test_clock_stretch_timeout();
        // test_bus_error();
        // test_bus_error_stop();
        // test_underrun();
        // test_length_error();
        // test_measured_rise_error();
        // test_transaction_timeout();

        check(test_name != "no test selected", "uncomment one test call");
        $display("PASS: %0s", test_name);
        $finish;
    end

    initial begin
        #3_000_000;
        $display("FAIL: %0s: simulation watchdog expired", test_name);
        $finish;
    end
endmodule
