//
// User core top-level — Atari 800XL for Analogue Pocket
//
// Thin Verilog glue only (APF bridge, PLL, data loaders, I2S, input mapping).
// All Atari logic, memory and video framing live in the simulatable VHDL
// wrapper rtl/pocket/atari800_pocket.vhd.
//
// Instantiated by the real top-level: apf_top
//

`default_nettype none

module core_top (

//
// physical connections
//

///////////////////////////////////////////////////
// clock inputs 74.25mhz. not phase aligned, so treat these domains as asynchronous

input   wire            clk_74a, // mainclk1
input   wire            clk_74b, // mainclk1

///////////////////////////////////////////////////
// cartridge interface
// switches between 3.3v and 5v mechanically
// output enable for multibit translators controlled by pic32

// GBA AD[15:8]
inout   wire    [7:0]   cart_tran_bank2,
output  wire            cart_tran_bank2_dir,

// GBA AD[7:0]
inout   wire    [7:0]   cart_tran_bank3,
output  wire            cart_tran_bank3_dir,

// GBA A[23:16]
inout   wire    [7:0]   cart_tran_bank1,
output  wire            cart_tran_bank1_dir,

// GBA [7] PHI#
// GBA [6] WR#
// GBA [5] RD#
// GBA [4] CS1#/CS#
//     [3:0] unwired
inout   wire    [7:4]   cart_tran_bank0,
output  wire            cart_tran_bank0_dir,

// GBA CS2#/RES#
inout   wire            cart_tran_pin30,
output  wire            cart_tran_pin30_dir,
// when GBC cart is inserted, this signal when low or weak will pull GBC /RES low with a special circuit
// the goal is that when unconfigured, the FPGA weak pullups won't interfere.
// thus, if GBC cart is inserted, FPGA must drive this high in order to let the level translators
// and general IO drive this pin.
output  wire            cart_pin30_pwroff_reset,

// GBA IRQ/DRQ
inout   wire            cart_tran_pin31,
output  wire            cart_tran_pin31_dir,

// infrared
input   wire            port_ir_rx,
output  wire            port_ir_tx,
output  wire            port_ir_rx_disable,

// GBA link port
inout   wire            port_tran_si,
output  wire            port_tran_si_dir,
inout   wire            port_tran_so,
output  wire            port_tran_so_dir,
inout   wire            port_tran_sck,
output  wire            port_tran_sck_dir,
inout   wire            port_tran_sd,
output  wire            port_tran_sd_dir,

///////////////////////////////////////////////////
// cellular psram 0 and 1, two chips (64mbit x2 dual die per chip)

output  wire    [21:16] cram0_a,
inout   wire    [15:0]  cram0_dq,
input   wire            cram0_wait,
output  wire            cram0_clk,
output  wire            cram0_adv_n,
output  wire            cram0_cre,
output  wire            cram0_ce0_n,
output  wire            cram0_ce1_n,
output  wire            cram0_oe_n,
output  wire            cram0_we_n,
output  wire            cram0_ub_n,
output  wire            cram0_lb_n,

output  wire    [21:16] cram1_a,
inout   wire    [15:0]  cram1_dq,
input   wire            cram1_wait,
output  wire            cram1_clk,
output  wire            cram1_adv_n,
output  wire            cram1_cre,
output  wire            cram1_ce0_n,
output  wire            cram1_ce1_n,
output  wire            cram1_oe_n,
output  wire            cram1_we_n,
output  wire            cram1_ub_n,
output  wire            cram1_lb_n,

///////////////////////////////////////////////////
// sdram, 512mbit 16bit

output  wire    [12:0]  dram_a,
output  wire    [1:0]   dram_ba,
inout   wire    [15:0]  dram_dq,
output  wire    [1:0]   dram_dqm,
output  wire            dram_clk,
output  wire            dram_cke,
output  wire            dram_ras_n,
output  wire            dram_cas_n,
output  wire            dram_we_n,

///////////////////////////////////////////////////
// sram, 1mbit 16bit

output  wire    [16:0]  sram_a,
inout   wire    [15:0]  sram_dq,
output  wire            sram_oe_n,
output  wire            sram_we_n,
output  wire            sram_ub_n,
output  wire            sram_lb_n,

///////////////////////////////////////////////////
// vblank driven by dock for sync in a certain mode

input   wire            vblank,

///////////////////////////////////////////////////
// i/o to 6515D breakout usb uart

output  wire            dbg_tx,
input   wire            dbg_rx,

///////////////////////////////////////////////////
// i/o pads near jtag connector user can solder to

output  wire            user1,
input   wire            user2,

///////////////////////////////////////////////////
// RFU internal i2c bus

inout   wire            aux_sda,
output  wire            aux_scl,

///////////////////////////////////////////////////
// RFU, do not use
output  wire            vpll_feed,


//
// logical connections
//

///////////////////////////////////////////////////
// video, audio output to scaler
output  wire    [23:0]  video_rgb,
output  wire            video_rgb_clock,
output  wire            video_rgb_clock_90,
output  wire            video_de,
output  wire            video_skip,
output  wire            video_vs,
output  wire            video_hs,

output  wire            audio_mclk,
input   wire            audio_adc,
output  wire            audio_dac,
output  wire            audio_lrck,

///////////////////////////////////////////////////
// bridge bus connection
// synchronous to clk_74a
output  wire            bridge_endian_little,
input   wire    [31:0]  bridge_addr,
input   wire            bridge_rd,
output  reg     [31:0]  bridge_rd_data,
input   wire            bridge_wr,
input   wire    [31:0]  bridge_wr_data,

///////////////////////////////////////////////////
// controller data
//
// key bitmap:
//   [0]    dpad_up
//   [1]    dpad_down
//   [2]    dpad_left
//   [3]    dpad_right
//   [4]    face_a
//   [5]    face_b
//   [6]    face_x
//   [7]    face_y
//   [8]    trig_l1
//   [9]    trig_r1
//   [10]   trig_l2
//   [11]   trig_r2
//   [12]   trig_l3
//   [13]   trig_r3
//   [14]   face_select
//   [15]   face_start
//   [31:28] type
// joy values - unsigned
//   [ 7: 0] lstick_x
//   [15: 8] lstick_y
//   [23:16] rstick_x
//   [31:24] rstick_y
// trigger values - unsigned
//   [ 7: 0] ltrig
//   [15: 8] rtrig
//
input   wire    [31:0]  cont1_key,
input   wire    [31:0]  cont2_key,
input   wire    [31:0]  cont3_key,
input   wire    [31:0]  cont4_key,
input   wire    [31:0]  cont1_joy,
input   wire    [31:0]  cont2_joy,
input   wire    [31:0]  cont3_joy,
input   wire    [31:0]  cont4_joy,
input   wire    [15:0]  cont1_trig,
input   wire    [15:0]  cont2_trig,
input   wire    [15:0]  cont3_trig,
input   wire    [15:0]  cont4_trig

);

// not using the IR port, so turn off both the LED, and
// disable the receive circuit to save power
assign port_ir_tx = 0;
assign port_ir_rx_disable = 1;

// bridge endianness
assign bridge_endian_little = 0;

// cart is unused, so set all level translators accordingly
// directions are 0:IN, 1:OUT
assign cart_tran_bank3 = 8'hzz;
assign cart_tran_bank3_dir = 1'b0;
assign cart_tran_bank2 = 8'hzz;
assign cart_tran_bank2_dir = 1'b0;
assign cart_tran_bank1 = 8'hzz;
assign cart_tran_bank1_dir = 1'b0;
assign cart_tran_bank0 = 4'hf;
assign cart_tran_bank0_dir = 1'b1;
assign cart_tran_pin30 = 1'b0;      // reset or cs2, we let the hw control it by itself
assign cart_tran_pin30_dir = 1'bz;
assign cart_pin30_pwroff_reset = 1'b0;  // hardware can control this
assign cart_tran_pin31 = 1'bz;      // input
assign cart_tran_pin31_dir = 1'b0;  // input

// link port is unused, set to input only to be safe
// each bit may be bidirectional in some applications
assign port_tran_so = 1'bz;
assign port_tran_so_dir = 1'b0;     // SO is output only
assign port_tran_si = 1'bz;
assign port_tran_si_dir = 1'b0;     // SI is input only
assign port_tran_sck = 1'bz;
assign port_tran_sck_dir = 1'b0;    // clock direction can change
assign port_tran_sd = 1'bz;
assign port_tran_sd_dir = 1'b0;     // SD is input and not used

// tie off the rest of the pins we are not using
// (cram0 = disk/cartridge storage, cram1 = extended RAM: both are driven by
// the PSRAM controllers below)

assign dram_a = 'h0;
assign dram_ba = 'h0;
assign dram_dq = {16{1'bZ}};
assign dram_dqm = 'h0;
assign dram_clk = 'h0;
assign dram_cke = 'h0;
assign dram_ras_n = 'h1;
assign dram_cas_n = 'h1;
assign dram_we_n = 'h1;

assign sram_a = 'h0;
assign sram_dq = {16{1'bZ}};
assign sram_oe_n  = 1;
assign sram_we_n  = 1;
assign sram_ub_n  = 1;
assign sram_lb_n  = 1;

assign dbg_tx = 1'bZ;
assign user1 = 1'bZ;
assign aux_scl = 1'bZ;
assign vpll_feed = 1'bZ;


// for bridge write data, we just broadcast it to all bus devices
// for bridge read data, we have to mux it
// add your own devices here
always @(*) begin
    casex(bridge_addr)
    default: begin
        bridge_rd_data <= 0;
    end
    32'hF8xxxxxx: begin
        bridge_rd_data <= cmd_bridge_rd_data;
    end
    endcase
end

// runtime settings, latched on clk_74a from interact.json writes
    reg  [3:0]      arm_stretch = 0;    // clk_74a pulses are too short for the
    wire            soft_reset_arm = (arm_stretch != 0);   // 28.7 MHz sampler:
                                                           // stretch to ~8 cycles
    reg             boot_basic = 0;     // 0 = boot-window Option held: self-test/cart
    reg  [7:0]      h_pos = 8'd12;      // capture-skip pixels (picture moves left);
                                        // 12 = centered (hardware-tuned on the Pocket)
    reg             stereo_en = 0;      // 1 = second POKEY at $D210 (right channel)
    reg             pal_en = 0;         // 1 = PAL machine (312 lines, 50 Hz)
    reg  [2:0]      ram_size_en = 3'd1; // RAM_SELECT: 0 64K, 1 128K (130XE),
                                        // 2/3 320K Compy/Rambo, 4/5 576K
                                        // Compy/Rambo, 6 1088K
    reg  [3:0]      cart_detach_stretch = 0;
    reg  [3:0]      disk_detach_stretch = 0;
    wire            cart_detach_74 = (cart_detach_stretch != 0);
    wire            disk_detach_74 = (disk_detach_stretch != 0);
always @(posedge clk_74a) begin
    if(arm_stretch != 0)
        arm_stretch <= arm_stretch - 1'b1;
    if(cart_detach_stretch != 0)
        cart_detach_stretch <= cart_detach_stretch - 1'b1;
    if(disk_detach_stretch != 0)
        disk_detach_stretch <= disk_detach_stretch - 1'b1;
    if(bridge_wr) begin
        casex(bridge_addr)
        32'h00000050: begin
            arm_stretch <= 4'hF;    // "Reset" action in interact.json
        end
        32'h00000054: begin
            boot_basic <= bridge_wr_data[0];    // "Boot to BASIC" check
        end
        32'h00000058: begin
            h_pos <= bridge_wr_data[7:0];       // "Screen position" slider
        end
        32'h0000005C: begin
            cart_detach_stretch <= 4'hF;        // "Detach Cartridge" action
            arm_stretch <= 4'hF;                //   ... and cold boot
        end
        32'h00000060: begin
            disk_detach_stretch <= 4'hF;        // "Detach Disk" action
        end
        32'h00000064: begin
            stereo_en <= bridge_wr_data[0];     // "Stereo POKEY" check
        end
        32'h00000068: begin
            pal_en <= bridge_wr_data[0];        // "PAL (50 Hz)" check
        end
        32'h0000006C: begin
            ram_size_en <= bridge_wr_data[2:0]; // "Memory size" list
        end
        endcase
    end
end


//
// host/target command handler
//
    wire            reset_n;                // driven by host commands, can be used as core-wide reset
    wire    [31:0]  cmd_bridge_rd_data;

// bridge host commands
// synchronous to clk_74a
    wire            status_boot_done = pll_core_locked_s;
    wire            status_setup_done = pll_core_locked_s; // rising edge triggers a target command
    wire            status_running = reset_n; // we are running as soon as reset_n goes high

    wire            dataslot_requestread;
    wire    [15:0]  dataslot_requestread_id;
    wire            dataslot_requestread_ack = 1;
    wire            dataslot_requestread_ok = 1;

    wire            dataslot_requestwrite;
    wire    [15:0]  dataslot_requestwrite_id;
    wire    [31:0]  dataslot_requestwrite_size;
    wire            dataslot_requestwrite_ack = 1;
    wire            dataslot_requestwrite_ok = 1;

    wire            dataslot_update;
    wire    [15:0]  dataslot_update_id;
    wire    [31:0]  dataslot_update_size;

    wire            dataslot_allcomplete;

    wire     [31:0] rtc_epoch_seconds;
    wire     [31:0] rtc_date_bcd;
    wire     [31:0] rtc_time_bcd;
    wire            rtc_valid;

    wire            savestate_supported;
    wire    [31:0]  savestate_addr;
    wire    [31:0]  savestate_size;
    wire    [31:0]  savestate_maxloadsize;

    wire            savestate_start;
    wire            savestate_start_ack;
    wire            savestate_start_busy;
    wire            savestate_start_ok;
    wire            savestate_start_err;

    wire            savestate_load;
    wire            savestate_load_ack;
    wire            savestate_load_busy;
    wire            savestate_load_ok;
    wire            savestate_load_err;

    wire            osnotify_inmenu;

// bridge target commands
// synchronous to clk_74a

    reg             target_dataslot_read;
    reg             target_dataslot_write;
    reg             target_dataslot_getfile;    // require additional param/resp structs to be mapped
    reg             target_dataslot_openfile;   // require additional param/resp structs to be mapped

    wire            target_dataslot_ack;
    wire            target_dataslot_done;
    wire    [2:0]   target_dataslot_err;

    reg     [15:0]  target_dataslot_id;
    reg     [31:0]  target_dataslot_slotoffset;
    reg     [31:0]  target_dataslot_bridgeaddr;
    reg     [31:0]  target_dataslot_length;

    wire    [31:0]  target_buffer_param_struct; // to be mapped/implemented when using some Target commands
    wire    [31:0]  target_buffer_resp_struct;  // to be mapped/implemented when using some Target commands

// bridge data slot access
// synchronous to clk_74a

    wire    [9:0]   datatable_addr;
    wire            datatable_wren;
    wire    [31:0]  datatable_data;
    wire    [31:0]  datatable_q;

core_bridge_cmd icb (

    .clk                ( clk_74a ),
    .reset_n            ( reset_n ),

    .bridge_endian_little   ( bridge_endian_little ),
    .bridge_addr            ( bridge_addr ),
    .bridge_rd              ( bridge_rd ),
    .bridge_rd_data         ( cmd_bridge_rd_data ),
    .bridge_wr              ( bridge_wr ),
    .bridge_wr_data         ( bridge_wr_data ),

    .status_boot_done       ( status_boot_done ),
    .status_setup_done      ( status_setup_done ),
    .status_running         ( status_running ),

    .dataslot_requestread       ( dataslot_requestread ),
    .dataslot_requestread_id    ( dataslot_requestread_id ),
    .dataslot_requestread_ack   ( dataslot_requestread_ack ),
    .dataslot_requestread_ok    ( dataslot_requestread_ok ),

    .dataslot_requestwrite      ( dataslot_requestwrite ),
    .dataslot_requestwrite_id   ( dataslot_requestwrite_id ),
    .dataslot_requestwrite_size ( dataslot_requestwrite_size ),
    .dataslot_requestwrite_ack  ( dataslot_requestwrite_ack ),
    .dataslot_requestwrite_ok   ( dataslot_requestwrite_ok ),

    .dataslot_update            ( dataslot_update ),
    .dataslot_update_id         ( dataslot_update_id ),
    .dataslot_update_size       ( dataslot_update_size ),

    .dataslot_allcomplete   ( dataslot_allcomplete ),

    .rtc_epoch_seconds      ( rtc_epoch_seconds ),
    .rtc_date_bcd           ( rtc_date_bcd ),
    .rtc_time_bcd           ( rtc_time_bcd ),
    .rtc_valid              ( rtc_valid ),

    .savestate_supported    ( savestate_supported ),
    .savestate_addr         ( savestate_addr ),
    .savestate_size         ( savestate_size ),
    .savestate_maxloadsize  ( savestate_maxloadsize ),

    .savestate_start        ( savestate_start ),
    .savestate_start_ack    ( savestate_start_ack ),
    .savestate_start_busy   ( savestate_start_busy ),
    .savestate_start_ok     ( savestate_start_ok ),
    .savestate_start_err    ( savestate_start_err ),

    .savestate_load         ( savestate_load ),
    .savestate_load_ack     ( savestate_load_ack ),
    .savestate_load_busy    ( savestate_load_busy ),
    .savestate_load_ok      ( savestate_load_ok ),
    .savestate_load_err     ( savestate_load_err ),

    .osnotify_inmenu        ( osnotify_inmenu ),

    .target_dataslot_read       ( target_dataslot_read ),
    .target_dataslot_write      ( target_dataslot_write ),
    .target_dataslot_getfile    ( target_dataslot_getfile ),
    .target_dataslot_openfile   ( target_dataslot_openfile ),

    .target_dataslot_ack        ( target_dataslot_ack ),
    .target_dataslot_done       ( target_dataslot_done ),
    .target_dataslot_err        ( target_dataslot_err ),

    .target_dataslot_id         ( target_dataslot_id ),
    .target_dataslot_slotoffset ( target_dataslot_slotoffset ),
    .target_dataslot_bridgeaddr ( target_dataslot_bridgeaddr ),
    .target_dataslot_length     ( target_dataslot_length ),

    .target_buffer_param_struct ( target_buffer_param_struct ),
    .target_buffer_resp_struct  ( target_buffer_resp_struct ),

    .datatable_addr         ( datatable_addr ),
    .datatable_wren         ( datatable_wren ),
    .datatable_data         ( datatable_data ),
    .datatable_q            ( datatable_q )

);



////////////////////////////////////////////////////////////////////////////////////////
// clocks
////////////////////////////////////////////////////////////////////////////////////////

    wire    clk_core;       // 28.6875 MHz Atari machine clock (16 x 1.79 MHz)
    wire    clk_vid;        // 7.171875 MHz = clk_core/4, pixel clock to the scaler
    wire    clk_vid_90;     // +90 degrees for the scaler DDR clock

    wire    pll_core_locked;
    wire    pll_core_locked_s;
synch_3 s01(pll_core_locked, pll_core_locked_s, clk_74a);

mf_pllbase mp1 (
    .refclk         ( clk_74a ),
    .rst            ( 0 ),

    .outclk_0       ( clk_core ),
    .outclk_1       ( clk_vid ),
    .outclk_2       ( clk_vid_90 ),
    .outclk_3       ( ),
    .outclk_4       ( ),

    .locked         ( pll_core_locked )
);


////////////////////////////////////////////////////////////////////////////////////////
// reset sequencing
//
// APF streams the data slots while reset_n is LOW, so the loaders and BRAMs
// run on PLL lock alone. The Atari itself is released only after reset_n
// rises (all slots loaded). The interact.json "Reset" action re-runs the
// Atari cold start without reloading files.
////////////////////////////////////////////////////////////////////////////////////////

    wire reset_n_s;
    wire pll_locked_core_s;
synch_3 s02(reset_n, reset_n_s, clk_core);
synch_3 s03(pll_core_locked, pll_locked_core_s, clk_core);

    wire soft_reset_arm_s;
synch_3 s04(soft_reset_arm, soft_reset_arm_s, clk_core);

    reg  [23:0] soft_reset_cnt = 0;
    reg         soft_reset_arm_d = 0;
    wire        prompt_reset_req;       // "RESET ATARI?" answered with A
always @(posedge clk_core) begin
    soft_reset_arm_d <= soft_reset_arm_s;
    if((soft_reset_arm_s && ~soft_reset_arm_d) || prompt_reset_req) begin
        soft_reset_cnt <= 24'hFFFFFF;   // ~0.6 s of reset at 28.7 MHz
    end else if(soft_reset_cnt != 0) begin
        soft_reset_cnt <= soft_reset_cnt - 1'b1;
    end
end
    wire soft_reset = (soft_reset_cnt != 0);

    wire atari_reset_n = reset_n_s & pll_locked_core_s & ~soft_reset;


////////////////////////////////////////////////////////////////////////////////////////
// data loaders: OS ROM (slot base 0x10000000), BASIC (0x20000000), cart (0x30000000)
// byte streams into the wrapper's BRAM write port; mutually exclusive in time.
////////////////////////////////////////////////////////////////////////////////////////

    wire        os_wr;
    wire [16:0] os_addr;
    wire [7:0]  os_data;

data_loader #(
    .ADDRESS_MASK_UPPER_4       ( 4'h1 ),
    .ADDRESS_SIZE               ( 17 ),
    .WRITE_MEM_CLOCK_DELAY      ( 4 ),
    .OUTPUT_WORD_SIZE           ( 1 )
) dl_os (
    .clk_74a            ( clk_74a ),
    .clk_memory         ( clk_core ),

    .bridge_wr          ( bridge_wr ),
    .bridge_endian_little ( bridge_endian_little ),
    .bridge_addr        ( bridge_addr ),
    .bridge_wr_data     ( bridge_wr_data ),

    .write_en           ( os_wr ),
    .write_addr         ( os_addr ),
    .write_data         ( os_data )
);

    wire        basic_wr;
    wire [16:0] basic_addr;
    wire [7:0]  basic_data;

data_loader #(
    .ADDRESS_MASK_UPPER_4       ( 4'h2 ),
    .ADDRESS_SIZE               ( 17 ),
    .WRITE_MEM_CLOCK_DELAY      ( 4 ),
    .OUTPUT_WORD_SIZE           ( 1 )
) dl_basic (
    .clk_74a            ( clk_74a ),
    .clk_memory         ( clk_core ),

    .bridge_wr          ( bridge_wr ),
    .bridge_endian_little ( bridge_endian_little ),
    .bridge_addr        ( bridge_addr ),
    .bridge_wr_data     ( bridge_wr_data ),

    .write_en           ( basic_wr ),
    .write_addr         ( basic_addr ),
    .write_data         ( basic_data )
);

    wire        cart_wr;
    wire [23:0] cart_addr;
    wire [15:0] cart_data;

data_loader #(
    .ADDRESS_MASK_UPPER_4       ( 4'h3 ),
    .ADDRESS_SIZE               ( 24 ),
    .WRITE_MEM_CLOCK_DELAY      ( 10 ),
    .OUTPUT_WORD_SIZE           ( 2 )
) dl_cart (
    .clk_74a            ( clk_74a ),
    .clk_memory         ( clk_core ),

    .bridge_wr          ( bridge_wr ),
    .bridge_endian_little ( bridge_endian_little ),
    .bridge_addr        ( bridge_addr ),
    .bridge_wr_data     ( bridge_wr_data ),

    .write_en           ( cart_wr ),
    .write_addr         ( cart_addr ),
    .write_data         ( cart_data )
);

// merge the three byte streams (registered; only one loader fires at a time)
    reg         loader_en;
    reg  [1:0]  loader_region;      // 00=OS 01=BASIC 10=cart
    reg  [16:0] loader_addr;
    reg  [7:0]  loader_data;
always @(posedge clk_core) begin
    loader_en <= os_wr | basic_wr;
    if(os_wr) begin
        loader_region <= 2'b00;
        loader_addr   <= os_addr;
        loader_data   <= os_data;
    end else if(basic_wr) begin
        loader_region <= 2'b01;
        loader_addr   <= basic_addr;
        loader_data   <= basic_data;
    end
end


////////////////////////////////////////////////////////////////////////////////////////
// disk image loader (slot base 0x40000000): 16-bit words into PSRAM via the wrapper
////////////////////////////////////////////////////////////////////////////////////////

    wire        disk_wr;
    wire [23:0] disk_waddr;
    wire [15:0] disk_wdata;

data_loader #(
    .ADDRESS_MASK_UPPER_4       ( 4'h4 ),
    .ADDRESS_SIZE               ( 24 ),
    .WRITE_MEM_CLOCK_DELAY      ( 10 ),
    .OUTPUT_WORD_SIZE           ( 2 )
) dl_disk (
    .clk_74a            ( clk_74a ),
    .clk_memory         ( clk_core ),

    .bridge_wr          ( bridge_wr ),
    .bridge_endian_little ( bridge_endian_little ),
    .bridge_addr        ( bridge_addr ),
    .bridge_wr_data     ( bridge_wr_data ),

    .write_en           ( disk_wr ),
    .write_addr         ( disk_waddr ),
    .write_data         ( disk_wdata )
);

////////////////////////////////////////////////////////////////////////////////////////
// reset prompt trigger: a cartridge (slot 2) or disk (slot 3) load started
// from the menu while the core runs (host reset_n high; the initial loads at
// startup happen in reset and boot the machine anyway). Both the write
// request (0082) and the slot update (008A) count; the wrapper restarts its
// wait on each and shows the question once the load stream is quiet.
////////////////////////////////////////////////////////////////////////////////////////

    reg  [3:0]  ask_stretch = 0;
    reg         ds_reqw_d = 0, ds_upd_d = 0;
    wire        load_ask_74 = (ask_stretch != 0);
always @(posedge clk_74a) begin
    ds_reqw_d <= dataslot_requestwrite;
    ds_upd_d  <= dataslot_update;
    if(ask_stretch != 0)
        ask_stretch <= ask_stretch - 1'b1;
    if(reset_n &&
       ((dataslot_requestwrite && !ds_reqw_d &&
         (dataslot_requestwrite_id == 16'd2 || dataslot_requestwrite_id == 16'd3)) ||
        (dataslot_update && !ds_upd_d &&
         (dataslot_update_id == 16'd2 || dataslot_update_id == 16'd3))))
        ask_stretch <= 4'hF;
end
    wire load_ask_s;
synch_3 s16(load_ask_74, load_ask_s, clk_core);

////////////////////////////////////////////////////////////////////////////////////////
// disk slot size: on dataslot_update (re-pick) take the size directly; after the
// initial load (allcomplete) poll the datatable (registered addr AND output = the
// value arrives 2 reads later; sizes may populate late, so retry for ~2 s).
// slot index 3 (position in data.json) -> datatable address 3*2+1 = 7.
////////////////////////////////////////////////////////////////////////////////////////

    reg  [9:0]  datatable_addr_r = 10'd7;
    assign datatable_addr = datatable_addr_r;
    assign datatable_wren = 1'b0;
    assign datatable_data = 32'h0;

    wire [3:0]  sio_mounted;

    reg  [23:0] disk_size_74 = 0;
    reg         disk_size_tog_74 = 0;
    reg         allcomplete_d = 0;
    reg  [4:0]  dt_tries = 0;
    reg  [21:0] dt_wait = 0;      // ~56 ms between tries at 74.25 MHz
    reg  [1:0]  dt_lat = 0;

always @(posedge clk_74a) begin
    allcomplete_d <= dataslot_allcomplete;
    dt_lat <= {dt_lat[0], 1'b0};

    if(dataslot_update && dataslot_update_id == 16'd3) begin
        disk_size_74     <= dataslot_update_size[23:0];
        disk_size_tog_74 <= ~disk_size_tog_74;
        dt_tries <= 0;
        // no automatic reset here any more: the wrapper asks
        // "RESET ATARI?" after every cartridge/disk load from the menu
        // (A = cold boot, B = keep running, e.g. a multi-disk swap)
    end else if(dataslot_allcomplete && ~allcomplete_d) begin
        dt_tries <= 5'd20;         // start the poll sequence
        dt_wait  <= 22'd4;
    end else if(dt_tries != 0) begin
        if(dt_wait != 0) begin
            dt_wait <= dt_wait - 1'b1;
            if(dt_wait == 22'd2)
                dt_lat <= 2'b01;   // addr has been stable; latch pipeline
        end else begin
            // datatable_q now reflects address 7 (2-cycle read latency covered
            // by the long wait); accept a nonzero size, else retry
            if(datatable_q[23:0] != 0) begin
                disk_size_74     <= datatable_q[23:0];
                disk_size_tog_74 <= ~disk_size_tog_74;
                dt_tries <= 0;
            end else begin
                dt_tries <= dt_tries - 1'b1;
                dt_wait  <= 22'h3FFFFF;   // ~56 ms
            end
        end
    end
end

    wire disk_size_tog_s;
synch_3 s08(disk_size_tog_74, disk_size_tog_s, clk_core);

////////////////////////////////////////////////////////////////////////////////////////
// PSRAM (cram0): backs the disk image. Single client (the wrapper's storage port).
////////////////////////////////////////////////////////////////////////////////////////

    wire        st_req, st_we;
    wire [21:0] st_addr;
    wire [15:0] st_wdata;
    wire [1:0]  st_be;
    reg  [15:0] st_rdata;
    reg         st_ack;

    wire        ps_busy, ps_read_avail;
    wire [15:0] ps_data_out;
    reg         ps_write_en, ps_read_en;

    reg  [1:0]  ps_st = 0;   // 0 idle, 1 wait-write, 2 wait-read

always @(posedge clk_core) begin
    ps_write_en <= 0;
    ps_read_en  <= 0;
    st_ack      <= 0;

    case(ps_st)
    2'd0: begin
        if(st_req && !ps_busy && !st_ack) begin
            if(st_we) begin
                ps_write_en <= 1;
                ps_st <= 2'd1;
            end else begin
                ps_read_en <= 1;
                ps_st <= 2'd2;
            end
        end
    end
    2'd1: begin
        // write: controller raises busy then drops it when finished
        if(!ps_busy && !ps_write_en) begin
            st_ack <= 1;
            ps_st  <= 2'd0;
        end
    end
    2'd2: begin
        if(ps_read_avail) begin
            st_rdata <= ps_data_out;
            st_ack   <= 1;
            ps_st    <= 2'd0;
        end
    end
    default: ps_st <= 2'd0;
    endcase
end

psram #(
    .CLOCK_SPEED    ( 28.6875 )
) disk_psram (
    .clk            ( clk_core ),

    .bank_sel       ( 1'b0 ),
    .addr           ( st_addr ),

    .write_en       ( ps_write_en ),
    .data_in        ( st_wdata ),
    .write_high_byte( st_be[1] ),
    .write_low_byte ( st_be[0] ),

    .read_en        ( ps_read_en ),
    .read_avail     ( ps_read_avail ),
    .data_out       ( ps_data_out ),

    .busy           ( ps_busy ),

    .cram_a         ( cram0_a ),
    .cram_dq        ( cram0_dq ),
    .cram_wait      ( cram0_wait ),
    .cram_clk       ( cram0_clk ),
    .cram_adv_n     ( cram0_adv_n ),
    .cram_cre       ( cram0_cre ),
    .cram_ce0_n     ( cram0_ce0_n ),
    .cram_ce1_n     ( cram0_ce1_n ),
    .cram_oe_n      ( cram0_oe_n ),
    .cram_we_n      ( cram0_we_n ),
    .cram_ub_n      ( cram0_ub_n ),
    .cram_lb_n      ( cram0_lb_n )
);

////////////////////////////////////////////////////////////////////////////////////////
// PSRAM (cram1): extended RAM banks above 128 KB (320K / 576K / 1088K modes).
// Single client: the wrapper's memory server, at most one access per Atari
// bus cycle, so no arbitration. Same glue as the disk PSRAM above.
////////////////////////////////////////////////////////////////////////////////////////

    wire        xr_req, xr_we;
    wire [21:0] xr_addr;
    wire [15:0] xr_wdata;
    wire [1:0]  xr_be;
    reg  [15:0] xr_rdata;
    reg         xr_ack;

    wire        xps_busy, xps_read_avail;
    wire [15:0] xps_data_out;
    reg         xps_write_en, xps_read_en;

    reg  [1:0]  xps_st = 0;  // 0 idle, 1 wait-write, 2 wait-read

always @(posedge clk_core) begin
    xps_write_en <= 0;
    xps_read_en  <= 0;
    xr_ack       <= 0;

    case(xps_st)
    2'd0: begin
        if(xr_req && !xps_busy && !xr_ack) begin
            if(xr_we) begin
                xps_write_en <= 1;
                xps_st <= 2'd1;
            end else begin
                xps_read_en <= 1;
                xps_st <= 2'd2;
            end
        end
    end
    2'd1: begin
        if(!xps_busy && !xps_write_en) begin
            xr_ack <= 1;
            xps_st <= 2'd0;
        end
    end
    2'd2: begin
        if(xps_read_avail) begin
            xr_rdata <= xps_data_out;
            xr_ack   <= 1;
            xps_st   <= 2'd0;
        end
    end
    default: xps_st <= 2'd0;
    endcase
end

psram #(
    .CLOCK_SPEED    ( 28.6875 )
) xram_psram (
    .clk            ( clk_core ),

    .bank_sel       ( 1'b0 ),
    .addr           ( xr_addr ),

    .write_en       ( xps_write_en ),
    .data_in        ( xr_wdata ),
    .write_high_byte( xr_be[1] ),
    .write_low_byte ( xr_be[0] ),

    .read_en        ( xps_read_en ),
    .read_avail     ( xps_read_avail ),
    .data_out       ( xps_data_out ),

    .busy           ( xps_busy ),

    .cram_a         ( cram1_a ),
    .cram_dq        ( cram1_dq ),
    .cram_wait      ( cram1_wait ),
    .cram_clk       ( cram1_clk ),
    .cram_adv_n     ( cram1_adv_n ),
    .cram_cre       ( cram1_cre ),
    .cram_ce0_n     ( cram1_ce0_n ),
    .cram_ce1_n     ( cram1_ce1_n ),
    .cram_oe_n      ( cram1_oe_n ),
    .cram_we_n      ( cram1_we_n ),
    .cram_ub_n      ( cram1_ub_n ),
    .cram_lb_n      ( cram1_lb_n )
);

////////////////////////////////////////////////////////////////////////////////////////
// input mapping (Pocket pad -> Atari joystick 1/2 + console keys + two virtual keys)
////////////////////////////////////////////////////////////////////////////////////////

    wire [31:0] cont1_key_s, cont2_key_s;
synch_3 #(.WIDTH(32)) s05(cont1_key, cont1_key_s, clk_core);
synch_3 #(.WIDTH(32)) s06(cont2_key, cont2_key_s, clk_core);

// JOY*_n is active-low FRLDU: bit0=up 1=down 2=left 3=right 4=fire
    wire [4:0] joy1_n = ~{ cont1_key_s[4],   // A -> fire
                           cont1_key_s[3],   // right
                           cont1_key_s[2],   // left
                           cont1_key_s[1],   // down
                           cont1_key_s[0] }; // up
    wire [4:0] joy2_n = ~{ cont2_key_s[4],
                           cont2_key_s[3],
                           cont2_key_s[2],
                           cont2_key_s[1],
                           cont2_key_s[0] };

    wire boot_basic_s;
synch_3 s07(boot_basic, boot_basic_s, clk_core);
    wire [7:0] h_pos_s;
synch_3 #(.WIDTH(8)) s10(h_pos, h_pos_s, clk_core);
    wire cart_detach_s, disk_detach_s;
synch_3 s11(cart_detach_74, cart_detach_s, clk_core);
synch_3 s12(disk_detach_74, disk_detach_s, clk_core);
    wire stereo_s, pal_s;
synch_3 s13(stereo_en, stereo_s, clk_core);
synch_3 s14(pal_en, pal_s, clk_core);
    wire [2:0] ram_size_s;   // quasi-static; the wrapper samples it in reset
synch_3 #(.WIDTH(3)) s15(ram_size_en, ram_size_s, clk_core);

    wire consol_start  = cont1_key_s[15];    // Start button
    wire consol_select = cont1_key_s[14];    // Select button
    wire consol_option = cont1_key_s[7];     // Y
    wire key_return    = cont1_key_s[5];     // B -> Return
    wire key_space     = cont1_key_s[6];     // X -> Space


////////////////////////////////////////////////////////////////////////////////////////
// the Atari (VHDL wrapper: core + BRAM memory + video framer + cart parser)
////////////////////////////////////////////////////////////////////////////////////////

    wire [7:0]  vid_r, vid_g, vid_b;
    wire        vid_de, vid_hs, vid_vs;
    wire [15:0] audio_l_pcm, audio_r_pcm;

atari800_pocket atari (
    .clk_core       ( clk_core ),
    .clk_vid        ( clk_vid ),
    .reset_n        ( atari_reset_n ),

    .loader_en      ( loader_en ),
    .loader_region  ( loader_region ),
    .loader_addr    ( loader_addr ),
    .loader_data    ( loader_data ),

    .video_r        ( vid_r ),
    .video_g        ( vid_g ),
    .video_b        ( vid_b ),
    .video_de       ( vid_de ),
    .video_hs       ( vid_hs ),
    .video_vs       ( vid_vs ),

    .audio_l        ( audio_l_pcm ),
    .audio_r        ( audio_r_pcm ),

    .joy1_n         ( joy1_n ),
    .joy2_n         ( joy2_n ),
    .consol_start   ( consol_start ),
    .consol_select  ( consol_select ),
    .consol_option  ( consol_option ),
    .key_return     ( key_return ),
    .key_space      ( key_space ),
    .cart_detach    ( cart_detach_s ),
    .disk_detach    ( disk_detach_s ),
    .boot_basic     ( boot_basic_s ),

    .disk_ld_en     ( disk_wr ),
    .disk_ld_addr   ( disk_waddr[23:1] ),
    .disk_ld_data   ( disk_wdata ),

    .cart_ld_en     ( cart_wr ),
    .cart_ld_addr   ( cart_addr[23:1] ),
    .cart_ld_data   ( cart_data ),

    .h_pos          ( h_pos_s ),
    .stereo         ( stereo_s ),
    .pal            ( pal_s ),
    .ram_size       ( ram_size_s ),

    .disk_size      ( disk_size_74 ),
    .disk_size_tog  ( disk_size_tog_s ),

    .st_req         ( st_req ),
    .st_we          ( st_we ),
    .st_addr        ( st_addr ),
    .st_wdata       ( st_wdata ),
    .st_be          ( st_be ),
    .st_rdata       ( st_rdata ),
    .st_ack         ( st_ack ),

    .xr_req         ( xr_req ),
    .xr_we          ( xr_we ),
    .xr_addr        ( xr_addr ),
    .xr_wdata       ( xr_wdata ),
    .xr_be          ( xr_be ),
    .xr_rdata       ( xr_rdata ),
    .xr_ack         ( xr_ack ),

    .disk_act       ( ),

    .load_ask       ( load_ask_s ),
    .reset_req      ( prompt_reset_req ),

    .dbg_sio_cmd_ready ( ),
    .dbg_sio_cmd_bytes ( ),
    .dbg_sio_tx_pulse  ( ),
    .dbg_sio_tx_data   ( ),
    .dbg_sio_mounted   ( sio_mounted ),
    .dbg_sio_lines     ( ),
    .dbg_sof        ( ),
    .dbg_blank      ( ),
    .dbg_mem_done   ( ),
    .dbg_mem_addr   ( ),
    .dbg_mem_write  ( ),
    .dbg_mem_rdata  ( ),
    .dbg_mem_wdata  ( ),
    .dbg_prompt     ( )
);


////////////////////////////////////////////////////////////////////////////////////////
// video out to the scaler: 352x240 active in a 456x262 raster @ 7.171875 MHz
////////////////////////////////////////////////////////////////////////////////////////

assign video_rgb_clock = clk_vid;
assign video_rgb_clock_90 = clk_vid_90;
assign video_rgb = {vid_r, vid_g, vid_b};
assign video_de = vid_de;
assign video_skip = 1'b0;
assign video_vs = vid_vs;
assign video_hs = vid_hs;


////////////////////////////////////////////////////////////////////////////////////////
// audio out (I2S, 48 kHz; source samples are 16-bit signed on clk_core)
////////////////////////////////////////////////////////////////////////////////////////

sound_i2s #(
    .CHANNEL_WIDTH  ( 16 ),
    .SIGNED_INPUT   ( 1 )
) i2s (
    .clk_74a        ( clk_74a ),
    .clk_audio      ( clk_core ),

    .audio_l        ( audio_l_pcm ),
    .audio_r        ( audio_r_pcm ),

    .audio_mclk     ( audio_mclk ),
    .audio_lrck     ( audio_lrck ),
    .audio_dac      ( audio_dac )
);

endmodule
