`timescale 1ns / 1ps

module tb_my_i2c_write_master_basys3;
    wire [6:0] passed;
    i2c_write_case #(1, 100_000, 1, 1, 0, 0, 0) standard_case(passed[0]);
    i2c_write_case #(2, 400_000, 2, 1, 0, 0, 0) fast_case(passed[1]);
    i2c_write_case #(3, 1_000_000, 0, 0, 0, 0, 0) plus_case(passed[2]);
    i2c_write_case #(4, 1_000_000, 3, 0, 800, 1, 0) slower_case(passed[3]);
    i2c_write_case #(5, 1_000_000, 3, 0, 800, 0, 1) reject_budget(passed[4]);
    i2c_write_case #(6, 1_000_000, 0, 1, 0, 0, 1) reject_oled(passed[5]);
    i2c_write_case #(7, 0, 1, 1, 0, 0, 1) reject_unset(passed[6]);
    initial begin
        wait (&passed);
        $display("PASS: my_i2c_write_master_basys3");
        $finish;
    end
    initial #8_000_000 $fatal(1, "Test watchdog expired");
endmodule

module i2c_write_case #(
    parameter integer ID=1, HZ=100_000, MODE=1, SSD1306=1,
        CUSTOM_SETUP_NS=0, ALLOW_SLOWER=0, REJECT=0
)(output reg passed);
    reg clk=0, reset=1, start=0, target_sda_low=0, target_scl_low=0;
    reg [10:0] length=0;
    tri1 scl, sda;
    wire busy, done, nack, timeout_error, timing_violation;
    wire [3:0] error_code, error_state, debug_led;
    wire [10:0] byte_index, error_byte_index;
    reg [7:0] data_1, data_2, data_3, data_4;
    assign sda = target_sda_low ? 1'b0 : 1'bz;
    assign scl = target_scl_low ? 1'b0 : 1'bz;
    always #5 clk=~clk;
    // Test the same four-cycle byte_data latency used by oled_sensor_display.
    always @(posedge clk) begin
        data_1 <= byte_index == 0 ? 8'h40 : 8'h81;
        data_2 <= data_1;
        data_3 <= data_2;
        data_4 <= data_3;
    end
    my_i2c_write_master_basys3 #(
        .I2C_HZ(HZ), .MODE(MODE), .SSD1306(SSD1306), .TIMEOUT_MS(1), .BYTE_MAX(129),
        .ALLOW_SLOWER(ALLOW_SLOWER), .DATA_SETUP_MIN_NS(CUSTOM_SETUP_NS),
        .SDA_RISE_BOUND_NS(80), .SDA_FALL_BOUND_NS(80),
        .SCL_RISE_BOUND_NS(70), .SCL_FALL_BOUND_NS(70)
    ) dut (
        .clk(clk), .reset(reset), .start(start), .address(7'h3C), .length(length),
        .byte_data(data_4), .byte_index(byte_index), .busy(busy), .done(done),
        .nack(nack), .timeout_error(timeout_error), .timing_violation(timing_violation),
        .error_code(error_code), .error_state(error_state), .error_byte_index(error_byte_index),
        .debug_led(debug_led), .sda(sda), .scl(scl)
    );

    localparam integer LOW_NS=HZ<=100_000 ? 4700 : HZ<=400_000 ? 1300 : 500;
    localparam integer HIGH_NS=HZ<=100_000 ? 4000 : HZ<=400_000 ? 600 : 260;
    localparam integer FREE_NS=HZ<=100_000 ? 4700 : HZ<=400_000 ? 1300 : 500;
    localparam integer START_STOP_NS=HZ<=100_000 ? 4000 : HZ<=400_000 ? 600 : 260;
    localparam integer BASE_SETUP_NS=HZ<=100_000 ? 250 : HZ<=400_000 ? 100 : 50;
    localparam integer SETUP_NS=CUSTOM_SETUP_NS>BASE_SETUP_NS ? CUSTOM_SETUP_NS : BASE_SETUP_NS;
    localparam integer HOLD_NS=SSD1306 ? 300 : 0;
    localparam integer PERIOD_NS=HZ>0 ? 1_000_000_000/HZ : 0;
    time prev_fall=0, prev_rise=0, prev_sda=0, last_start=0, last_stop=0;
    integer starts=0, stops=0;
    bit watch_bus=0, in_packet=0, first_fall=0;
    always @(sda) if (watch_bus) begin
        if (scl===1'b1) begin
            if (sda===1'b0) begin
                if (last_stop && $time-last_stop<FREE_NS) $fatal(1, "case %0d tBUF", ID);
                starts++;
                in_packet=1; first_fall=1; last_start=$time; prev_rise=0;
            end else if (sda===1'b1 && in_packet) begin
                if ($time-prev_rise<START_STOP_NS) $fatal(1, "case %0d tSU;STO", ID);
                stops++;
                in_packet=0; last_stop=$time;
            end
        end else if (in_packet && !target_sda_low && !dut.ack_bit &&
                     $time-prev_fall<HOLD_NS) $fatal(1, "case %0d tHD;DAT", ID);
        prev_sda=$time;
    end
    always @(negedge scl) if (watch_bus && in_packet) begin
        if (first_fall) begin
            if ($time-last_start<START_STOP_NS) $fatal(1, "case %0d tHD;STA", ID);
            first_fall=0;
        end else if ($time-prev_rise<HIGH_NS) $fatal(1, "case %0d tHIGH", ID);
        prev_fall=$time;
    end
    always @(posedge scl) if (watch_bus && in_packet) begin
        if ($time-prev_fall<LOW_NS) $fatal(1, "case %0d tLOW", ID);
        if ($time-prev_sda<SETUP_NS) $fatal(1, "case %0d tSU;DAT", ID);
        if (prev_rise && $time-prev_rise<PERIOD_NS) $fatal(1, "case %0d period", ID);
        prev_rise=$time;
    end

    task launch(input [10:0] qty);
        @(negedge clk); length=qty; start=1;
        @(negedge clk); start=0;
    endtask
    task finish_request(input [3:0] expected);
        wait(done); @(negedge clk);
        if (busy || error_code!==expected || debug_led!==expected)
            $fatal(1, "case %0d expected error %0d, got %0d", ID, expected, error_code);
        if (nack!==(expected==3 || expected==4) ||
            timeout_error!==(expected>=5) || timing_violation!==(expected==1))
            $fatal(1, "case %0d inconsistent status", ID);
        @(negedge clk);
        if (done) $fatal(1, "case %0d done is not a pulse", ID);
    endtask
    task receive_byte(input [7:0] expected, input bit ack);
        reg [7:0] value;
        for (integer i=7; i>=0; i--) begin
            @(posedge scl); value[i]=sda;
        end
        if (value!==expected) $fatal(1,"case %0d received %h instead of %h", ID, value, expected);
        @(negedge scl); #350;
        target_sda_low=ack;
        @(posedge scl);
        if (sda!==!ack || dut.sda_low) $fatal(1, "case %0d Master did not release ACK", ID);
        @(negedge scl); #350; target_sda_low=0;
    endtask
    task receive_request(input integer bytes, input integer nack_at, input bit stretch);
        @(negedge sda);
        if (scl!==1'b1) $fatal(1, "case %0d expected START", ID);
        if (stretch) begin
            @(negedge scl); #100;
            target_scl_low=1;
            #25_000; target_scl_low=0;
        end
        receive_byte(8'h78, nack_at!=0);
        if (bytes>0 && nack_at!=0) receive_byte(8'h40, nack_at!=1);
        if (bytes>1 && nack_at!=0 && nack_at!=1) receive_byte(8'h81, nack_at!=2);
        @(posedge sda);
    endtask

    initial begin
        passed=0;
        #100; @(negedge clk); reset=0; watch_bus=1;
        if (REJECT) begin
            launch(0); finish_request(1);
            if (starts || scl!==1 || sda!==1) $fatal(1, "case %0d invalid config drove bus", ID);
        end else begin
            launch(130); finish_request(2);
            fork
                begin launch(0); finish_request(0); end
                receive_request(0, -1, 0);
            join
            fork
                begin launch(1); finish_request(0); end
                receive_request(1, -1, 0);
            join
            fork
                begin launch(2); finish_request(0); end
                receive_request(2, -1, 1);
            join
            fork
                begin launch(1); finish_request(3); end
                receive_request(1, 0, 0);
            join
            fork
                begin launch(2); finish_request(4); end
                receive_request(2, 2, 0);
            join
            if (error_byte_index!==1 || starts!==5 || stops!==5)
                $fatal(1, "case %0d packet boundaries or error index", ID);
            watch_bus=0;
            target_sda_low=1; launch(0); finish_request(6); target_sda_low=0;
            fork
                begin launch(0); finish_request(5); end
                begin @(negedge sda); @(negedge scl); #100; target_scl_low=1; end
            join
            if (dut.scl_low || dut.sda_low) $fatal(1, "case %0d timeout left bus driven", ID);
            target_scl_low=0;
            fork
                begin launch(0); finish_request(0); end
                receive_request(0, -1, 0);
            join
        end
        passed=1;
    end
endmodule
