`timescale 1ns / 1ps
module tb_ssd1306_writer;
    reg clk=0, reset=1, update=0, strict_start=0, fast_start=0;
    always #5 clk=~clk;
    tri1 sda, scl, strict_sda, strict_scl, fast_sda, fast_scl;
    reg ack_enabled=1, ack_low=0;
    assign sda = ack_low ? 1'b0 : 1'bz;
    wire ready, error, nack_seen, timeout_seen;
    wire strict_done, strict_timing_error;
    wire [3:0] strict_error_code;
    reg hold_fast_scl=0;
    assign fast_scl = hold_fast_scl ? 1'b0 : 1'bz;
    wire fast_done, fast_nack, fast_timeout;
    wire [3:0] fast_error_code;
    bit in_fast_packet=0;
    time fast_rise=0, fast_fall=0;

    oled_sensor_display #(.I2C_HZ(250_000), .OLED_HEIGHT(32), .POWERUP_MS(0)) display (
        .clk(clk), .reset(reset), .update(update), .valid_mask(3'b111),
        .temperature(8'd25), .humidity(8'd60), .distance(9'd123),
        .oled_sda(sda), .oled_scl(scl), .ready(ready), .error(error),
        .nack_seen(nack_seen), .timeout_seen(timeout_seen)
    );
    i2c_master_write #(.I2C_HZ(200_000), .MODE(1), .ALLOW_SLOWER(0)) strict (
        .clk(clk), .reset(reset), .start(strict_start), .address(7'h3c),
        .length(11'd0), .byte_data(8'd0), .byte_index(), .busy(),
        .done(strict_done), .nack(), .timeout_error(),
        .timing_violation(strict_timing_error), .error_code(strict_error_code),
        .error_state(), .error_byte_index(), .byte_valid(1'b1),
        .error_bit_index(), .error_lines(), .cleanup_timeout(),
        .sda(strict_sda), .scl(strict_scl)
    );
    // Assumed pin bounds for exercising Fast-mode. Check hardware before using them.
    i2c_master_write #(.I2C_HZ(200_000), .MODE(2), .TIMEOUT_MS(1),
        .SDA_RISE_BOUND_NS(200), .SDA_FALL_BOUND_NS(200),
        .SCL_RISE_BOUND_NS(200), .SCL_FALL_BOUND_NS(200)) fast (
        .clk(clk), .reset(reset), .start(fast_start), .address(7'h3c),
        .length(11'd0), .byte_data(8'd0), .byte_index(), .busy(),
        .done(fast_done), .nack(fast_nack), .timeout_error(fast_timeout),
        .timing_violation(), .error_code(fast_error_code),
        .error_state(), .error_byte_index(), .byte_valid(1'b1),
        .error_bit_index(), .error_lines(), .cleanup_timeout(), .sda(fast_sda), .scl(fast_scl)
    );

    always @(fast_sda) if (!reset && fast_scl===1'b1) begin
        in_fast_packet=(fast_sda===1'b0);
        fast_rise=0; fast_fall=0;
    end
    always @(negedge fast_scl) if (in_fast_packet) begin
        if (fast_rise && $time-fast_rise<600) $fatal(1, "Fast SCL High too short");
        fast_fall=$time;
    end
    always @(posedge fast_scl) if (in_fast_packet) begin
        if (fast_fall && $time-fast_fall<1300) $fatal(1, "Fast SCL Low too short");
        if (fast_rise && $time-fast_rise<5000) $fatal(1, "Fast request speed exceeded");
        fast_rise=$time;
    end

    task start_fast;
        @(negedge clk); fast_start=1;
        @(negedge clk); fast_start=0;
    endtask

    bit in_packet=0, first_fall=0;
    integer packets=0, bits=0, bytes=0;
    reg [7:0] received;
    time last_start=0, last_stop=0, last_rise=0, last_fall=0, last_sda=0;

    function integer expected_size(input integer packet);
        if (packet==0) expected_size=27;
        else if (packet==9) expected_size=3;
        else if (packet==10) expected_size=1; // NACK on the address.
        else if (packet%2==1) expected_size=5;
        else expected_size=130;
    endfunction

    task check_byte(input [7:0] value);
        if (bytes==0 && value!==8'h78) $fatal(1, "Wrong OLED write address");
        if (bytes==1 && value!==((packets>0 && packets<9 && packets%2==0) ? 8'h40 : 8'h00))
            $fatal(1, "Wrong OLED control byte");
        if (packets==0 && ((bytes==2 && value!==8'hae) ||
            (bytes==12 && value!==8'h20) || (bytes==13 && value!==8'h02)))
            $fatal(1, "Wrong OLED initialization");
        if (packets>0 && packets<9 && packets%2==1 &&
            ((bytes==2 && value!==(8'hb0+8'((packets-1)/2))) ||
             (bytes==3 && value!==8'h00) || (bytes==4 && value!==8'h10)))
            $fatal(1, "Wrong page or starting column");
        if (packets==2 && bytes==4 && value!==8'h7f)
            $fatal(1, "The center column of T was not ready when sampled");
        if (packets==8 && bytes>=2 && value!==0) $fatal(1, "Blank page was not cleared");
        if (packets==9 && bytes==2 && value!==8'haf) $fatal(1, "Display ON missing");
    endtask

    always @(sda) if (!reset) begin
        if (scl===1'b1 && sda===1'b0) begin
            if (in_packet) $fatal(1, "Unexpected START inside an OLED packet");
            if (last_stop && $time-last_stop<1300) $fatal(1, "Bus Free too short");
            in_packet=1; first_fall=1; last_start=$time; last_rise=0;
            bits=0; bytes=0;
        end else if (scl===1'b1 && sda===1'b1 && in_packet) begin
            if ($time-last_rise<600) $fatal(1, "STOP Setup too short");
            if (bytes!=expected_size(packets)) $fatal(1, "Wrong packet length");
            in_packet=0; last_stop=$time; packets++;
        end else if (in_packet && $time-last_fall<300)
            $fatal(1, "SSD1306 SDAIN Hold too short");
        last_sda=$time;
    end

    always @(negedge scl) if (in_packet) begin
        if (first_fall) begin
            if ($time-last_start<600) $fatal(1, "START Hold too short");
            first_fall=0;
        end else if ($time-last_rise<600) $fatal(1, "SCL High too short");
        last_fall=$time;
        if (bits==8) begin
            #400; ack_low=ack_enabled;
        end else if (bits==0) begin
            #400; ack_low=0;
        end
    end

    always @(posedge scl) if (in_packet) begin
        if ($time-last_fall<1300) $fatal(1, "SCL Low too short");
        if (last_rise && $time-last_rise<4000) $fatal(1, "OLED requested speed exceeded");
        if ($time-last_sda<100) $fatal(1, "DATA Setup too short");
        last_rise=$time;
        if (bits<8) begin
            received={received[6:0],sda};
            bits++;
        end else begin
            check_byte(received);
            if (sda!==(ack_enabled ? 1'b0 : 1'b1)) $fatal(1, "Unexpected ACK level");
            bytes++; bits=0;
        end
    end

    initial begin
        repeat (10) @(negedge clk);
        reset=0;
        @(negedge clk); strict_start=1;
        @(negedge clk); strict_start=0;
        if (!strict_done || !strict_timing_error || strict_error_code!=1 ||
            strict_sda!==1'b1 || strict_scl!==1'b1)
            $fatal(1, "Strict Standard configuration did not reject 200 kHz");
        start_fast();
        @(negedge fast_scl); hold_fast_scl=1;
        wait (fast_done);
        if (!fast_timeout || fast_error_code!=5 || fast_sda!==1'b1)
            $fatal(1, "SCL timeout did not release the bus");
        @(negedge clk); in_fast_packet=0; hold_fast_scl=0;
        start_fast();
        wait (fast_done);
        if (fast_timeout || !fast_nack || fast_error_code!=3 ||
            fast_sda!==1'b1 || fast_scl!==1'b1)
            $fatal(1, "Fast-mode did not send the address and STOP after recovery");
        wait (ready || error);
        if (error || packets!=10) $fatal(1, "OLED initial frame failed");
        @(negedge clk); ack_enabled=0; update=1;
        @(negedge clk); update=0;
        wait (error);
        if (!nack_seen || timeout_seen || ready || packets!=11 ||
            display.write_error_code!=3) $fatal(1, "OLED address NACK was not reported");
        $display("PASS: SSD1306 writer init, caps, timing, pixels, NACK and timeout recovery");
        $finish;
    end
    initial #80_000_000 $fatal(1, "Test watchdog expired");
endmodule
