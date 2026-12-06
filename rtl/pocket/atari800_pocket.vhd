---------------------------------------------------------------------------
-- atari800_pocket — Analogue Pocket wrapper around atari800core_simple_sdram
--
-- Everything risky lives here so it is GHDL-simulatable (the Verilog side,
-- core_top.v, stays thin: PLL, APF bridge, data_loader byte streams, I2S).
--
-- Contains:
--  * atari800core_simple_sdram (Mark Watson core, cycle_length=16,
--    NTSC or PAL (live `pal` input), mono or stereo POKEY (`stereo` input),
--    palette=0 => raw GTIA colour code on VIDEO_B)
--  * Memory server on the core's SDRAM_* handshake
--      0x000000-0x01FFFF  main RAM 128 KB   BRAM (64K base + 130XE banks)
--      0x020000-0x10FFFF  extended RAM      second PSRAM (xr_* port), used
--                                           by the 320K/576K/1088K modes
--      0x1F0000-0x1F1FFF  BASIC ROM  8 KB   BRAM
--      0x1F4000-0x1F7FFF  OS ROM    16 KB   BRAM (XL mode)
--      0x400000-0x7FFFFF  cartridge 4 MB    PSRAM via the storage arbiter
--    RAM_SELECT (memory size) comes from the `ram_size` input, latched
--    while the Atari is held in reset.
--    The APF streams data slots while the Atari is held in reset, so the
--    loader owns the BRAM write port during reset and the core owns it after
--    release — no dual-write-port RAM needed.
--  * Cartridge byte-stream parser: .CAR header (16-byte, type -> mapper mode)
--    or raw .rom (mode from size: 2K/4K/8K/16K).
--  * Video: 8-line capture ring (clk_core) read out as a genlocked 456x262
--    raster (352x240 active) on clk_vid = clk_core/4 (same PLL, 1 output line
--    per Atari line). Altirra palette applied on readout. This is the Tang
--    Nano scandoubler_480p pattern at 1x instead of 3x.
--  * Virtual keyboard: Return / Space injected into the POKEY scan matrix
--    from Pocket buttons (matrix protocol: index = NOT keyboard_scan,
--    response(0) low = pressed).
--  * Fast XEX loading: the boot loader the disk server hands out for a
--    mounted .xex (tools/xex_loader.py) reads the file through three bytes
--    at the end of its own block ($07FD status, $07FE data, $07FF command,
--    see xex_loader_pkg) instead of 19,200-baud SIO sectors. The wrapper
--    answers those reads from the disk image in PSRAM, one byte prefetched.
--  * Reset prompt: after a cartridge or disk is loaded from the Pocket menu
--    (load_ask from core_top), a "RESET ATARI?  A = YES  B = NO" box is
--    drawn over the picture once the load stream has gone quiet; A asks
--    core_top for a cold boot (reset_req), B keeps the machine running.
--    A and B are kept from the Atari while the box is up.
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.default_roms_pkg.all;
use work.xex_loader_pkg.all;
use work.osd_text_pkg.all;

entity atari800_pocket is
generic (
    -- first active output line (lines after start-of-field); must trail the
    -- capture write row by <8 lines. Verified in sim: first active Atari line
    -- is measured by the testbench; keep V_PIC_TOP = that + ~4.
    V_PIC_TOP : integer := 20;
    -- extra lines between start-of-field and the first active line in PAL:
    -- ANTIC raises vsync at line 255 of 262 (NTSC) but at line 275 of 312
    -- (PAL), so the picture starts 45 instead of 15 lines after SOF.
    V_PIC_TOP_PAL_EXTRA : integer := 30;
    -- reset prompt: the load stream must be quiet for 2**PROMPT_QUIET_BITS
    -- clk_core cycles before the box appears (23 = ~0.29 s; the testbench
    -- shortens it)
    PROMPT_QUIET_BITS : integer := 23
);
port (
    clk_core : in std_logic;   -- 28.6875 MHz (16 x 1.79 MHz NTSC)
    clk_vid  : in std_logic;   -- 7.171875 MHz = clk_core/4, same PLL
    reset_n  : in std_logic;   -- Atari reset (release after slots loaded)

    -- loader byte stream (clk_core domain, from data_loader instances)
    loader_en     : in std_logic;
    loader_region : in std_logic_vector(1 downto 0);  -- 00=OS 01=BASIC 10=cart
    loader_addr   : in std_logic_vector(16 downto 0); -- byte offset in slot
    loader_data   : in std_logic_vector(7 downto 0);

    -- video out (clk_vid domain, registered)
    video_r  : out std_logic_vector(7 downto 0);
    video_g  : out std_logic_vector(7 downto 0);
    video_b  : out std_logic_vector(7 downto 0);
    video_de : out std_logic;
    video_hs : out std_logic;
    video_vs : out std_logic;

    -- audio out (clk_core domain)
    audio_l : out std_logic_vector(15 downto 0);
    audio_r : out std_logic_vector(15 downto 0);

    -- inputs (clk_core domain, already synchronized)
    joy1_n        : in std_logic_vector(4 downto 0);  -- FRLDU, 0 = pressed
    joy2_n        : in std_logic_vector(4 downto 0);
    consol_start  : in std_logic;                     -- 1 = pressed
    consol_select : in std_logic;
    consol_option : in std_logic;
    key_return    : in std_logic;                     -- 1 = pressed
    key_space     : in std_logic;
    cart_detach   : in std_logic;                     -- pulse: unload cartridge
    disk_detach   : in std_logic;                     -- pulse: unmount disk
    boot_basic    : in std_logic;                     -- 1 = classic BASIC boot;
                                                      -- 0 (default) = hold Option
                                                      -- through the boot window so
                                                      -- the XL OS skips BASIC:
                                                      -- cart boots directly, no
                                                      -- cart drops into self-test

    -- disk image load stream (16-bit words from the disk data_loader)
    disk_ld_en   : in std_logic;
    disk_ld_addr : in std_logic_vector(22 downto 0);  -- 16-bit word address
    disk_ld_data : in std_logic_vector(15 downto 0);

    -- cartridge load stream (16-bit words; stored in PSRAM at +0x400000)
    cart_ld_en   : in std_logic;
    cart_ld_addr : in std_logic_vector(22 downto 0);
    cart_ld_data : in std_logic_vector(15 downto 0);

    -- horizontal picture position: skip this many leading active pixels
    -- per captured line (live from the interact slider)
    h_pos : in std_logic_vector(7 downto 0);

    -- machine options (clk_core domain, from Core Settings; quasi-static)
    --   stereo: 1 = second POKEY at $D210 on the right channel (mono
    --           software then plays on the left channel only)
    --   pal:    1 = PAL ANTIC/GTIA (312 lines, 50 Hz); software detects it
    --           at boot, so change it and then reset the Atari
    stereo : in std_logic := '0';
    pal    : in std_logic := '0';
    --   ram_size: RAM_SELECT code, taken over while reset_n = '0' (change
    --           it, then reset the Atari): 000 64K, 001 128K (130XE),
    --           010 320K Compy Shop, 011 320K Rambo, 100 576K Compy Shop,
    --           101 576K Rambo, 110 1088K; 111 (Axlon) is not offered and
    --           falls back to 128K
    ram_size : in std_logic_vector(2 downto 0) := "001";

    -- exact disk file size (from APF datatable; latch on toggle change)
    disk_size     : in std_logic_vector(23 downto 0);
    disk_size_tog : in std_logic;

    -- disk storage port (PSRAM in core_top; behavioral model in sim)
    st_req   : out std_logic;
    st_we    : out std_logic;
    st_addr  : out std_logic_vector(21 downto 0);
    st_wdata : out std_logic_vector(15 downto 0);
    st_be    : out std_logic_vector(1 downto 0);
    st_rdata : in  std_logic_vector(15 downto 0);
    st_ack   : in  std_logic;

    -- extended RAM port (second PSRAM in core_top, no other client): banks
    -- above 128 KB. Word address = Atari linear address / 2, so only
    -- 0x10000-0x87FFF is ever used. One access per Atari bus cycle.
    xr_req   : out std_logic;
    xr_we    : out std_logic;
    xr_addr  : out std_logic_vector(21 downto 0);
    xr_wdata : out std_logic_vector(15 downto 0);
    xr_be    : out std_logic_vector(1 downto 0);
    xr_rdata : in  std_logic_vector(15 downto 0) := (others => '0');
    xr_ack   : in  std_logic := '0';

    disk_act : out std_logic;

    -- reset prompt (clk_core domain): load_ask rises when the user loads a
    -- cartridge or disk from the menu while the Atari runs; reset_req is a
    -- one-cycle request for a cold boot (answer A)
    load_ask  : in  std_logic := '0';
    reset_req : out std_logic;

    -- debug taps (for the simulation testbench; unconnected in synthesis)
    dbg_sof       : out std_logic;
    dbg_blank     : out std_logic;
    dbg_sio_cmd_ready : out std_logic;
    dbg_sio_cmd_bytes : out std_logic_vector(39 downto 0);
    dbg_sio_tx_pulse  : out std_logic;
    dbg_sio_tx_data   : out std_logic_vector(7 downto 0);
    dbg_sio_mounted   : out std_logic_vector(3 downto 0);
    dbg_sio_lines     : out std_logic_vector(3 downto 0);  -- cmd,txd,rxd,e179
    dbg_mem_done  : out std_logic;                      -- complete pulse
    dbg_mem_addr  : out std_logic_vector(24 downto 0);  -- latched address
    dbg_mem_write : out std_logic;
    dbg_mem_rdata : out std_logic_vector(31 downto 0);
    dbg_mem_wdata : out std_logic_vector(7 downto 0);
    dbg_prompt    : out std_logic                       -- reset prompt shown
);
end atari800_pocket;

architecture rtl of atari800_pocket is

    -- core <-> memory server
    signal sdram_request      : std_logic;
    signal sdram_complete     : std_logic;
    signal sdram_read_en      : std_logic;
    signal sdram_write_en     : std_logic;
    signal sdram_addr         : std_logic_vector(24 downto 0);
    signal sdram_do           : std_logic_vector(31 downto 0); -- to core
    signal sdram_di           : std_logic_vector(31 downto 0); -- from core
    signal sdram_we32         : std_logic;
    signal sdram_we16         : std_logic;
    signal sdram_we8          : std_logic;

    -- latched transaction
    signal mreq_pending : std_logic := '0';
    signal mreq_write   : std_logic := '0';
    signal mreq_addr    : std_logic_vector(24 downto 0) := (others => '0');
    signal mreq_wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal mreq_wmask   : std_logic_vector(3 downto 0)  := (others => '0');
    signal mreq_stage   : unsigned(2 downto 0) := "000";
    signal mreq_queued  : std_logic := '0';

    -- byte-lane BRAM banks (single write port per lane; loader muxed in
    -- during reset). Word-indexed, 4 lanes of 8 bits.
    type ram_lane_t   is array (0 to 32767) of std_logic_vector(7 downto 0); -- 128 KB
    -- os_lane_t (16 KB) / basic_lane_t (8 KB) come from default_roms_pkg;
    -- the cartridge lives in PSRAM (4 MB window) since v0.4
    -- explicit zero init: matches hardware BRAM power-up AND keeps GHDL from
    -- reading 'U' (the OS warm-start signature check reads RAM before writing
    -- it; 'U' comparisons silently corrupt the branch flags in simulation)
    signal ram0 : ram_lane_t := (others => (others => '0'));
    signal ram1 : ram_lane_t := (others => (others => '0'));
    signal ram2 : ram_lane_t := (others => (others => '0'));
    signal ram3 : ram_lane_t := (others => (others => '0'));
    -- OS/BASIC power up holding AltirraOS-XL / Altirra BASIC so the core
    -- boots with no SD files; the optional data slots overwrite them.
    signal os0    : os_lane_t    := DEFAULT_OS_LANE0;
    signal os1    : os_lane_t    := DEFAULT_OS_LANE1;
    signal os2    : os_lane_t    := DEFAULT_OS_LANE2;
    signal os3    : os_lane_t    := DEFAULT_OS_LANE3;
    signal basic0 : basic_lane_t := DEFAULT_BASIC_LANE0;
    signal basic1 : basic_lane_t := DEFAULT_BASIC_LANE1;
    signal basic2 : basic_lane_t := DEFAULT_BASIC_LANE2;
    signal basic3 : basic_lane_t := DEFAULT_BASIC_LANE3;

    -- registered read data per bank (lane-wide)
    signal ram_q, os_q, basic_q : std_logic_vector(31 downto 0);
    signal cart_q : std_logic_vector(31 downto 0);   -- {psram_word, psram_word}
    signal mem_word : std_logic_vector(31 downto 0);

    -- memory-server cartridge access via PSRAM (arbiter client 0)
    signal crt_req, crt_we : std_logic := '0';
    signal crt_addr  : std_logic_vector(21 downto 0) := (others => '0');
    signal crt_wdata : std_logic_vector(15 downto 0) := (others => '0');
    signal crt_be    : std_logic_vector(1 downto 0) := "11";
    signal crt_ack   : std_logic;

    -- extended RAM above 128 KB (second PSRAM, direct port, no arbiter)
    signal xr_req_i, xr_we_i : std_logic := '0';
    signal xr_addr_i  : std_logic_vector(21 downto 0) := (others => '0');
    signal xr_wdata_i : std_logic_vector(15 downto 0) := (others => '0');
    signal xr_be_i    : std_logic_vector(1 downto 0) := "11";
    signal xram_q     : std_logic_vector(31 downto 0) := (others => '0');
    signal sel_xram   : std_logic;
    -- RAM_SELECT for the core, taken from ram_size while in reset
    signal ram_select_r : std_logic_vector(2 downto 0) := "001";

    -- load-stream queues into PSRAM (clients 1/2): {waddr22, wdata16}
    type ldq_t is array (0 to 3) of std_logic_vector(37 downto 0);
    signal dq  : ldq_t := (others => (others => '0'));
    signal dq_wp, dq_rp : unsigned(1 downto 0) := (others => '0');
    signal dq_cnt : unsigned(2 downto 0) := (others => '0');
    signal cq  : ldq_t := (others => (others => '0'));
    signal cq_wp, cq_rp : unsigned(1 downto 0) := (others => '0');
    signal cq_cnt : unsigned(2 downto 0) := (others => '0');

    -- sio server storage client (client 3)
    signal sio_req, sio_we, sio_ack : std_logic;
    signal sio_saddr  : std_logic_vector(21 downto 0);
    signal sio_swdata : std_logic_vector(15 downto 0);
    signal sio_sbe    : std_logic_vector(1 downto 0);

    -- fast XEX loader port (client 4). Armed while a .xex is mounted and the
    -- loader has not said DONE since the last Atari reset; START rewinds to
    -- file byte 0, PAUSE/RESUME bracket the loader's INITAD calls.
    signal fl_done    : std_logic := '0';
    signal fl_active  : std_logic := '0';
    signal fl_ptr     : unsigned(23 downto 0) := (others => '0');  -- next byte
    signal fl_byte    : std_logic_vector(7 downto 0) := (others => '0');
    signal fl_valid   : std_logic := '0';   -- fl_byte holds file byte fl_ptr
    signal fl_req     : std_logic := '0';
    signal fl_stale   : std_logic := '0';   -- drop the fetch in flight
    signal fl_ack     : std_logic;
    signal fl_eof     : std_logic;
    signal fl_q       : std_logic_vector(31 downto 0) := (others => '0');
    signal sel_fl, sel_fl_data : std_logic;
    signal sio_file_size : std_logic_vector(23 downto 0);
    signal sio_is_xex : std_logic;

    type owner_t is (OWN_NONE, OWN_CRT, OWN_DQ, OWN_CQ, OWN_SIO, OWN_FL);

    -- reset prompt
    type prompt_t is (PR_IDLE, PR_WAIT, PR_SHOW);
    signal pr_state   : prompt_t := PR_IDLE;
    signal pr_quiet   : unsigned(PROMPT_QUIET_BITS-1 downto 0) := (others => '0');
    signal pr_btn_ok  : std_logic := '0';   -- A and B released since the box came up
    signal pr_hold    : std_logic := '0';   -- keep masking until A/B are let go
    signal load_ask_d : std_logic := '0';
    signal prompt_on  : std_logic;
    signal btn_a, btn_b : std_logic;
    signal joy1_eff   : std_logic_vector(4 downto 0);
    signal key_return_eff : std_logic;
    signal reset_req_i : std_logic := '0';
    signal owner : owner_t := OWN_NONE;

    -- bank select of the in-flight transaction
    signal sel_ram, sel_os, sel_basic, sel_cart : std_logic;

    -- cartridge stream parser (16-bit words: [7:0]=even byte, [15:8]=odd)
    signal cart_w0, cart_w1 : std_logic_vector(15 downto 0) := (others => '0');
    signal cart_car_type   : unsigned(7 downto 0) := (others => '0');  -- CAR byte 7
    signal cart_is_car     : std_logic := '0';
    signal cart_max_word   : unsigned(22 downto 0) := (others => '0');
    signal cart_seen_data  : std_logic := '0';
    signal cart_mode       : std_logic_vector(7 downto 0) := (others => '0');

    -- video from core
    signal core_colour : std_logic_vector(7 downto 0);
    signal core_vs, core_hs, core_blank, core_pixce, core_sof : std_logic;

    -- capture side (clk_core)
    constant SRC_COLS  : integer := 352;
    constant SRC_LINES : integer := 240;
    signal de_in            : std_logic;
    signal de_d, sof_d      : std_logic := '0';
    signal wcol             : unsigned(8 downto 0) := (others => '0');
    signal acol             : unsigned(9 downto 0) := (others => '0');
    signal wrow             : unsigned(7 downto 0) := (others => '0');
    signal h_off_s          : unsigned(7 downto 0) := (others => '0');

    -- on-screen activity indicators (Tang scandoubler pattern): "D" block
    -- while the disk server transfers, "S" block while a command frame is
    -- on the SIO bus; stretched so single sectors stay visible
    signal d_stretch : unsigned(22 downto 0) := (others => '0');  -- ~0.29 s
    signal s_stretch : unsigned(21 downto 0) := (others => '0');  -- ~0.15 s
    signal d_on, s_on : std_logic;
    signal disk_act_i : std_logic;
    signal lb_we            : std_logic := '0';
    signal lb_waddr         : unsigned(11 downto 0) := (others => '0');
    signal lb_wdata         : std_logic_vector(7 downto 0) := (others => '0');
    signal sof_tog          : std_logic := '0';

    -- 8-line ring buffer, 8 slots x 512 cols
    type linebuf_t is array (0 to 4095) of std_logic_vector(7 downto 0);
    signal linebuf : linebuf_t;

    -- readout side (clk_vid)
    constant H_TOT : integer := 456;
    constant H_ACT : integer := 352;
    constant H_BP  : integer := 10;   -- DE starts at hx = 10 (after HS pulse)
    -- wrap guard if a SOF is dropped; must exceed the longest field
    -- (NTSC 262, PAL 312 lines), otherwise PAL would get a second VS per field
    constant V_TOT_SAFETY : integer := 330;
    signal sof_sync : std_logic_vector(2 downto 0) := (others => '0');
    signal sof_pix  : std_logic;
    signal sof_seen : std_logic := '0';
    signal hx : unsigned(8 downto 0) := (others => '0');
    signal vy : unsigned(8 downto 0) := (others => '0');
    signal v_pic_top_r : unsigned(8 downto 0) := to_unsigned(V_PIC_TOP, 9);
    signal code_q : std_logic_vector(7 downto 0);
    signal raddr_r : unsigned(11 downto 0) := (others => '0');
    signal pal_r, pal_g, pal_b : std_logic_vector(7 downto 0);
    signal de_s1, hs_s1, vs_s1 : std_logic := '0';
    signal de_s2, hs_s2, vs_s2 : std_logic := '0';

    -- virtual keyboard
    signal keyboard_scan     : std_logic_vector(5 downto 0);
    signal keyboard_response : std_logic_vector(1 downto 0);
    signal vkeys : std_logic_vector(63 downto 0) := (others => '0');

    -- SIO wiring core <-> disk server
    signal sio_command_w, sio_txd_w, sio_clock_w, sio_rxd_w : std_logic;
    signal enable_179 : std_logic;

    -- boot-window Option injection (~0.58 s at 28.6875 MHz; the OS samples
    -- Option once, early in the cold-start sequence)
    signal boot_opt_cnt : unsigned(23 downto 0) := (others => '1');
    signal consol_option_eff : std_logic;
    signal disk_mounted : std_logic;
    signal cart_present : std_logic;
    signal sio_mounted_i : std_logic_vector(3 downto 0);

    -- cold-boot poke: write COLDST ($0244) = 1 while reset is held so every
    -- reset is a true cold start (the OS's warm path skips the disk boot)
    signal cold_cnt  : unsigned(4 downto 0) := (others => '0');
    signal cold_wr   : std_logic := '0';
    signal reset_n_d : std_logic := '0';

    function car_mode_lut(t : unsigned(7 downto 0)) return std_logic_vector is
    begin
        -- CAR type -> core emulated_cartridge_select (full firmware
        -- car_type_map; the PSRAM window supports carts up to 4 MB)
        case to_integer(t) is
            when 1   => return x"01";  when 2   => return x"21";
            when 8   => return x"0D";  when 9   => return x"0B";
            when 10  => return x"0A";  when 11  => return x"08";
            when 12  => return x"30";  when 13  => return x"31";
            when 14  => return x"32";  when 15  => return x"04";
            when 17  => return x"0C";  when 21  => return x"14";
            when 22  => return x"0E";  when 23  => return x"33";
            when 24  => return x"34";  when 25  => return x"35";
            when 26  => return x"28";  when 27  => return x"29";
            when 28  => return x"2A";  when 29  => return x"2B";
            when 30  => return x"2C";  when 31  => return x"2D";
            when 32  => return x"2E";  when 33  => return x"38";
            when 34  => return x"39";  when 35  => return x"3A";
            when 36  => return x"3B";  when 37  => return x"3C";
            when 38  => return x"3D";  when 39  => return x"40";
            when 40  => return x"23";  when 41  => return x"02";
            when 42  => return x"03";  when 43  => return x"09";
            when 44  => return x"05";  when 45  => return x"06";
            when 46  => return x"12";  when 50  => return x"45";
            when 51  => return x"46";  when 52  => return x"47";
            when 54  => return x"24";  when 55  => return x"25";
            when 56  => return x"26";  when 57  => return x"16";
            when 58  => return x"17";  when 59  => return x"15";
            when 60  => return x"13";  when 63  => return x"20";
            when 64  => return x"2F";  when 69  => return x"48";
            when 70  => return x"49";  when 75  => return x"10";
            when others => return x"00"; -- unsupported -> no cart
        end case;
    end function;

    -- 5x7 glyphs for the activity blocks (row 0 = top; bit 4 = leftmost)
    function glyph_D(r : unsigned(2 downto 0)) return std_logic_vector is
    begin
        case to_integer(r) is
            when 0      => return "11110";
            when 6      => return "11110";
            when others => return "10001";
        end case;
    end function;
    function glyph_S(r : unsigned(2 downto 0)) return std_logic_vector is
    begin
        case to_integer(r) is
            when 0 => return "01110";
            when 1 => return "10001";
            when 2 => return "10000";
            when 3 => return "01110";
            when 4 => return "00001";
            when 5 => return "10001";
            when others => return "01110";
        end case;
    end function;

begin

    ------------------------------------------------------------------------
    -- Memory server: latch the core's 1-cycle SDRAM_REQUEST pulse, service
    -- from BRAM in 2 cycles, pulse SDRAM_REQUEST_COMPLETE with data held.
    ------------------------------------------------------------------------

    -- write mask reconstruction (same as tang_top.sv:336)
    process(clk_core)
        variable wmask : std_logic_vector(3 downto 0);
        variable wdata : std_logic_vector(31 downto 0);
    begin
        if rising_edge(clk_core) then
            sdram_complete <= '0';

            -- fast XEX port: keep file byte fl_ptr ready in fl_byte (one
            -- 16-bit PSRAM read through the arbiter; past the end of the
            -- file the byte is 0 and nothing is fetched)
            if fl_req = '1' then
                if fl_ack = '1' then
                    fl_req <= '0';
                    if fl_stale = '0' then
                        if fl_ptr(0) = '1' then
                            fl_byte <= st_rdata(15 downto 8);
                        else
                            fl_byte <= st_rdata(7 downto 0);
                        end if;
                        fl_valid <= '1';
                    end if;
                    fl_stale <= '0';
                end if;
            elsif fl_active = '1' and fl_valid = '0' then
                if fl_eof = '1' then
                    fl_byte  <= (others => '0');
                    fl_valid <= '1';
                else
                    fl_req <= '1';
                end if;
            end if;

            -- fast XEX port commands: a byte written to XEX_FAST_CMD_ADDR
            -- (the write still lands in RAM as well)
            if mreq_pending = '1' and mreq_write = '1' and mreq_stage = "000" and
               unsigned(mreq_addr) = to_unsigned(XEX_FAST_CMD_ADDR, 25) and
               sio_is_xex = '1' and fl_done = '0' then
                if unsigned(mreq_wdata(7 downto 0)) = to_unsigned(XEX_FAST_START, 8) then
                    fl_active <= '1';
                    fl_ptr    <= (others => '0');
                    fl_valid  <= '0';
                    fl_stale  <= fl_req and not fl_ack;
                elsif unsigned(mreq_wdata(7 downto 0)) = to_unsigned(XEX_FAST_RESUME, 8) then
                    fl_active <= '1';
                elsif unsigned(mreq_wdata(7 downto 0)) = to_unsigned(XEX_FAST_PAUSE, 8) then
                    fl_active <= '0';
                elsif unsigned(mreq_wdata(7 downto 0)) = to_unsigned(XEX_FAST_DONE, 8) then
                    fl_active <= '0';
                    fl_done   <= '1';
                end if;
            end if;

            -- latch a request pulse that lands while a transaction is in
            -- flight (the decoder pulses for exactly one cycle; tang_top
            -- learned the hard way that dropping it deadlocks the 6502)
            if (sdram_request and reset_n) = '1' and mreq_pending = '1' then
                mreq_queued <= '1';
            end if;

            if mreq_pending = '0' then
                if (sdram_request and reset_n) = '1' or mreq_queued = '1' then
                    mreq_queued <= '0';
                    if sdram_we32 = '1' then
                        wmask := "1111";
                        wdata := sdram_di;
                    elsif sdram_we16 = '1' then
                        if sdram_addr(1) = '1' then wmask := "1100"; else wmask := "0011"; end if;
                        wdata := sdram_di(15 downto 0) & sdram_di(15 downto 0);
                    elsif sdram_we8 = '1' then
                        case sdram_addr(1 downto 0) is
                            when "00"   => wmask := "0001";
                            when "01"   => wmask := "0010";
                            when "10"   => wmask := "0100";
                            when others => wmask := "1000";
                        end case;
                        wdata := sdram_di(7 downto 0) & sdram_di(7 downto 0) &
                                 sdram_di(7 downto 0) & sdram_di(7 downto 0);
                    else
                        wmask := "0000";
                        wdata := sdram_di;
                    end if;
                    mreq_pending <= '1';
                    mreq_write   <= sdram_write_en;
                    mreq_addr    <= sdram_addr;
                    mreq_wdata   <= wdata;
                    mreq_wmask   <= wmask;
                    mreq_stage   <= "000";
                end if;
            elsif sel_cart = '1' then
                -- cartridge window: single 16-bit PSRAM access (all core
                -- fetches are 8-bit wide; the byte shifter picks the lane)
                if crt_req = '0' and mreq_stage = "000" then
                    crt_req   <= '1';
                    crt_we    <= mreq_write;
                    crt_addr  <= std_logic_vector(unsigned(mreq_addr(21 downto 1)) + to_unsigned(2097152, 22)); -- +0x200000 words
                    crt_wdata <= mreq_wdata(15 downto 0);
                    if mreq_write = '0' then
                        crt_be <= "11";
                    elsif mreq_addr(0) = '1' then
                        crt_be <= "10";
                    else
                        crt_be <= "01";
                    end if;
                    mreq_stage <= "001";
                elsif crt_ack = '1' then
                    crt_req <= '0';
                    cart_q  <= st_rdata & st_rdata;
                    mreq_stage <= "010";
                elsif mreq_stage = "010" then
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                else
                    mreq_stage <= mreq_stage;   -- waiting for the arbiter
                end if;
            elsif sel_xram = '1' then
                -- extended RAM bank above 128 KB: one 16-bit access on the
                -- second PSRAM, same handshake as the cartridge path but
                -- with nobody to wait for (core accesses are 8-bit; writes
                -- carry the byte in both lanes, reads go through the byte
                -- shifter below)
                if xr_req_i = '0' and mreq_stage = "000" then
                    xr_req_i   <= '1';
                    xr_we_i    <= mreq_write;
                    xr_addr_i  <= mreq_addr(22 downto 1);
                    xr_wdata_i <= mreq_wdata(15 downto 0);
                    if mreq_write = '0' then
                        xr_be_i <= "11";
                    elsif mreq_addr(0) = '1' then
                        xr_be_i <= "10";
                    else
                        xr_be_i <= "01";
                    end if;
                    mreq_stage <= "001";
                elsif xr_ack = '1' then
                    xr_req_i <= '0';
                    xram_q   <= xr_rdata & xr_rdata;
                    mreq_stage <= "010";
                elsif mreq_stage = "010" then
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                end if;
            elsif mreq_stage = "100" and sel_fl = '1' then
                -- fast XEX port read, at the BRAM path's delivery point:
                -- status answers at once, data waits for the prefetch
                if sel_fl_data = '0' then
                    fl_q <= (fl_eof & "1000000") & (fl_eof & "1000000") &
                            (fl_eof & "1000000") & (fl_eof & "1000000");
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                    mreq_stage     <= "101";
                elsif fl_valid = '1' then
                    fl_q <= fl_byte & fl_byte & fl_byte & fl_byte;
                    fl_valid <= '0';
                    fl_ptr   <= fl_ptr + 1;
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                    mreq_stage     <= "101";
                end if;
            else
                mreq_stage <= mreq_stage + 1;
                -- deliver at ~6 cycles to match the SDRAM controller timing
                -- the core was proven against on the Tang Nano
                if mreq_stage = "100" then
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                end if;
            end if;

            -- an Atari reset ends any load; the port re-arms for the next boot
            if reset_n = '0' then
                fl_active <= '0';
                fl_done   <= '0';
                fl_valid  <= '0';
                fl_stale  <= fl_req and not fl_ack;
            end if;
        end if;
    end process;

    fl_eof <= '1' when fl_ptr >= unsigned(sio_file_size) else '0';
    sel_fl <= '1' when fl_active = '1' and mreq_write = '0' and
                       (unsigned(mreq_addr) = to_unsigned(XEX_FAST_STAT_ADDR, 25) or
                        unsigned(mreq_addr) = to_unsigned(XEX_FAST_DATA_ADDR, 25)) else '0';
    sel_fl_data <= '1' when sel_fl = '1' and
                            unsigned(mreq_addr) = to_unsigned(XEX_FAST_DATA_ADDR, 25) else '0';

    sel_ram   <= '1' when unsigned(mreq_addr) < to_unsigned(131072, 25) else '0';
    sel_basic <= '1' when mreq_addr(24 downto 13) = "000011111000" else '0';           -- 0x1F0000
    sel_os    <= '1' when mreq_addr(24 downto 14) = "00001111101"  else '0';           -- 0x1F4000
    sel_cart  <= '1' when mreq_addr(24 downto 22) = "010"          else '0';           -- 0x400000+
    sel_xram  <= '1' when unsigned(mreq_addr) >= to_unsigned(16#020000#, 25) and
                          unsigned(mreq_addr) <  to_unsigned(16#110000#, 25) else '0'; -- banks 8-67

    xr_req   <= xr_req_i;
    xr_we    <= xr_we_i;
    xr_addr  <= xr_addr_i;
    xr_wdata <= xr_wdata_i;
    xr_be    <= xr_be_i;

    -- memory size: follow the setting only while the Atari is in reset, so
    -- the banking never changes under a running program
    ram_sel_latch : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if reset_n = '0' then
                if ram_size = "111" then
                    ram_select_r <= "001";
                else
                    ram_select_r <= ram_size;
                end if;
            end if;
        end if;
    end process;

    -- read mux (registered lane data, valid at mreq_stage=01)
    mem_word <= fl_q    when sel_fl    = '1' else
                ram_q   when sel_ram   = '1' else
                basic_q when sel_basic = '1' else
                os_q    when sel_os    = '1' else
                cart_q  when sel_cart  = '1' else
                xram_q  when sel_xram  = '1' else
                (others => '1');

    -- the address decoder consumes the requested byte from bits [7:0], so
    -- shift the aligned word right by 8*addr[1:0] (same as tang_top.sv:320)
    with mreq_addr(1 downto 0) select
        sdram_do <= mem_word                                when "00",
                    x"00"     & mem_word(31 downto 8)       when "01",
                    x"0000"   & mem_word(31 downto 16)      when "10",
                    x"000000" & mem_word(31 downto 24)      when others;

    ------------------------------------------------------------------------
    -- BRAM banks. One write port per lane: loader during reset, core after.
    ------------------------------------------------------------------------
    mem_banks : process(clk_core)
        variable core_wr    : std_logic;
        variable widx_ram   : integer range 0 to 32767;
        variable widx_os    : integer range 0 to 4095;
        variable widx_basic : integer range 0 to 2047;

        variable lane       : integer range 0 to 3;
        variable l_addr_eff : unsigned(16 downto 0);
        variable l_write    : std_logic;
    begin
        if rising_edge(clk_core) then
            core_wr := mreq_pending and mreq_write;
            -- during-reset loader write (byte lane from stream address)
            l_write    := loader_en and not reset_n;
            l_addr_eff := unsigned(loader_addr);

            -- main RAM
            if cold_wr = '1' then
                ram0(145) <= x"01";      -- COLDST $0244 = word 0x91 lane 0
            elsif core_wr = '1' and sel_ram = '1' and mreq_stage = "000" then
                widx_ram := to_integer(unsigned(mreq_addr(16 downto 2)));
                if mreq_wmask(0) = '1' then ram0(widx_ram) <= mreq_wdata(7 downto 0);   end if;
                if mreq_wmask(1) = '1' then ram1(widx_ram) <= mreq_wdata(15 downto 8);  end if;
                if mreq_wmask(2) = '1' then ram2(widx_ram) <= mreq_wdata(23 downto 16); end if;
                if mreq_wmask(3) = '1' then ram3(widx_ram) <= mreq_wdata(31 downto 24); end if;
            end if;
            ram_q(7 downto 0)   <= ram0(to_integer(unsigned(mreq_addr(16 downto 2))));
            ram_q(15 downto 8)  <= ram1(to_integer(unsigned(mreq_addr(16 downto 2))));
            ram_q(23 downto 16) <= ram2(to_integer(unsigned(mreq_addr(16 downto 2))));
            ram_q(31 downto 24) <= ram3(to_integer(unsigned(mreq_addr(16 downto 2))));

            -- OS ROM: loader region 00 writes, core reads only
            if l_write = '1' and loader_region = "00" then
                widx_os := to_integer(l_addr_eff(13 downto 2));
                lane    := to_integer(l_addr_eff(1 downto 0));
                case lane is
                    when 0 => os0(widx_os) <= loader_data;
                    when 1 => os1(widx_os) <= loader_data;
                    when 2 => os2(widx_os) <= loader_data;
                    when 3 => os3(widx_os) <= loader_data;
                end case;
            end if;
            os_q(7 downto 0)   <= os0(to_integer(unsigned(mreq_addr(13 downto 2))));
            os_q(15 downto 8)  <= os1(to_integer(unsigned(mreq_addr(13 downto 2))));
            os_q(23 downto 16) <= os2(to_integer(unsigned(mreq_addr(13 downto 2))));
            os_q(31 downto 24) <= os3(to_integer(unsigned(mreq_addr(13 downto 2))));

            -- BASIC ROM: loader region 01
            if l_write = '1' and loader_region = "01" then
                widx_basic := to_integer(l_addr_eff(12 downto 2));
                lane       := to_integer(l_addr_eff(1 downto 0));
                case lane is
                    when 0 => basic0(widx_basic) <= loader_data;
                    when 1 => basic1(widx_basic) <= loader_data;
                    when 2 => basic2(widx_basic) <= loader_data;
                    when 3 => basic3(widx_basic) <= loader_data;
                end case;
            end if;
            basic_q(7 downto 0)   <= basic0(to_integer(unsigned(mreq_addr(12 downto 2))));
            basic_q(15 downto 8)  <= basic1(to_integer(unsigned(mreq_addr(12 downto 2))));
            basic_q(23 downto 16) <= basic2(to_integer(unsigned(mreq_addr(12 downto 2))));
            basic_q(31 downto 24) <= basic3(to_integer(unsigned(mreq_addr(12 downto 2))));

            -- (cartridge moved to PSRAM; served by the storage arbiter)
        end if;
    end process;

    ------------------------------------------------------------------------
    -- Cartridge stream parser (clk_core, active while reset held)
    ------------------------------------------------------------------------
    cart_parse : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if cart_detach = '1' then
                cart_seen_data <= '0';
                cart_is_car    <= '0';
                cart_max_word  <= (others => '0');
            elsif cart_ld_en = '1' then
                cart_seen_data <= '1';
                if unsigned(cart_ld_addr) = 0 then
                    cart_w0 <= cart_ld_data;          -- bytes 0,1
                    cart_is_car <= '0';
                    cart_max_word <= (others => '0');
                elsif unsigned(cart_ld_addr) = 1 then
                    cart_w1 <= cart_ld_data;          -- bytes 2,3
                    if cart_w0 = x"4143" and cart_ld_data = x"5452" then  -- "CART"
                        cart_is_car <= '1';
                    end if;
                elsif unsigned(cart_ld_addr) = 3 and cart_is_car = '1' then
                    cart_car_type <= unsigned(cart_ld_data(15 downto 8)); -- byte 7
                end if;
                if unsigned(cart_ld_addr) > cart_max_word then
                    cart_max_word <= unsigned(cart_ld_addr);
                end if;
            end if;

            -- latch mapper mode while in reset (stable long before release)
            if reset_n = '0' then
                if cart_seen_data = '0' then
                    cart_mode <= x"00";               -- no cartridge
                elsif cart_is_car = '1' then
                    cart_mode <= car_mode_lut(cart_car_type);
                else
                    -- raw .rom: size = (max word + 1) * 2 bytes
                    case to_integer(cart_max_word) is
                        when 1023   => cart_mode <= x"16";    -- 2K
                        when 2047   => cart_mode <= x"17";    -- 4K
                        when 4095   => cart_mode <= x"01";    -- 8K
                        when 8191   => cart_mode <= x"21";    -- 16K
                        when others => cart_mode <= x"00";
                    end case;
                end if;
            end if;
        end if;
    end process;

    ------------------------------------------------------------------------
    -- storage (PSRAM) arbiter: cart fetches (core, tight bus window) first,
    -- then the disk/cart load queues, then the SIO server (glacial anyway).
    -- CAR images: data starts at byte 16 -> queue at word address - 8.
    ------------------------------------------------------------------------
    queues : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if disk_ld_en = '1' and dq_cnt /= 4 then
                dq(to_integer(dq_wp)) <= disk_ld_addr(21 downto 0) & disk_ld_data;
                dq_wp <= dq_wp + 1;
            end if;
            if cart_ld_en = '1' and cq_cnt /= 4 then
                if cart_is_car = '1' and unsigned(cart_ld_addr) >= 8 then
                    cq(to_integer(cq_wp)) <= std_logic_vector(unsigned(cart_ld_addr(21 downto 0)) - 8) & cart_ld_data;
                    cq_wp <= cq_wp + 1;
                elsif cart_is_car = '0' then
                    cq(to_integer(cq_wp)) <= cart_ld_addr(21 downto 0) & cart_ld_data;
                    cq_wp <= cq_wp + 1;
                end if;
            end if;
            -- counters (grant-side decrements live in the arbiter process via
            -- rp; count here from both edges)
            if (disk_ld_en = '1' and dq_cnt /= 4) and not (owner = OWN_DQ and st_ack = '1') then
                dq_cnt <= dq_cnt + 1;
            elsif not (disk_ld_en = '1' and dq_cnt /= 4) and (owner = OWN_DQ and st_ack = '1') then
                dq_cnt <= dq_cnt - 1;
            end if;
            if (cart_ld_en = '1' and cq_cnt /= 4 and (cart_is_car = '0' or unsigned(cart_ld_addr) >= 8))
               and not (owner = OWN_CQ and st_ack = '1') then
                cq_cnt <= cq_cnt + 1;
            elsif not (cart_ld_en = '1' and cq_cnt /= 4 and (cart_is_car = '0' or unsigned(cart_ld_addr) >= 8))
               and (owner = OWN_CQ and st_ack = '1') then
                cq_cnt <= cq_cnt - 1;
            end if;
        end if;
    end process;

    arb : process(clk_core)
        variable q : std_logic_vector(37 downto 0);
    begin
        if rising_edge(clk_core) then
            case owner is
            when OWN_NONE =>
                st_req <= '0';
                if crt_req = '1' then
                    st_req   <= '1';
                    st_we    <= crt_we;
                    st_addr  <= crt_addr;
                    st_wdata <= crt_wdata;
                    st_be    <= crt_be;
                    owner    <= OWN_CRT;
                elsif dq_cnt /= 0 then
                    q := dq(to_integer(dq_rp));
                    st_req   <= '1';
                    st_we    <= '1';
                    st_addr  <= q(37 downto 16);
                    st_wdata <= q(15 downto 0);
                    st_be    <= "11";
                    owner    <= OWN_DQ;
                elsif cq_cnt /= 0 then
                    q := cq(to_integer(cq_rp));
                    st_req   <= '1';
                    st_we    <= '1';
                    st_addr  <= std_logic_vector(unsigned(q(37 downto 16)) + to_unsigned(2097152, 22)); -- +4 MB
                    st_wdata <= q(15 downto 0);
                    st_be    <= "11";
                    owner    <= OWN_CQ;
                elsif sio_req = '1' then
                    st_req   <= '1';
                    st_we    <= sio_we;
                    st_addr  <= sio_saddr;
                    st_wdata <= sio_swdata;
                    st_be    <= sio_sbe;
                    owner    <= OWN_SIO;
                elsif fl_req = '1' then
                    st_req   <= '1';
                    st_we    <= '0';
                    st_addr  <= std_logic_vector(fl_ptr(22 downto 1));  -- disk image at word 0
                    st_wdata <= (others => '0');
                    st_be    <= "11";
                    owner    <= OWN_FL;
                end if;
            when others =>
                if st_ack = '1' then
                    st_req <= '0';
                    if owner = OWN_DQ then
                        dq_rp <= dq_rp + 1;
                    elsif owner = OWN_CQ then
                        cq_rp <= cq_rp + 1;
                    end if;
                    owner  <= OWN_NONE;
                end if;
            end case;
        end if;
    end process;

    crt_ack <= st_ack when owner = OWN_CRT else '0';
    sio_ack <= st_ack when owner = OWN_SIO else '0';
    fl_ack  <= st_ack when owner = OWN_FL  else '0';

    ------------------------------------------------------------------------
    -- Video: capture ring (clk_core) -> genlocked 456x262 readout (clk_vid)
    ------------------------------------------------------------------------
    de_in <= not core_blank;
    dbg_sof   <= core_sof;
    dbg_blank <= core_blank;
    dbg_mem_done  <= sdram_complete;
    dbg_mem_addr  <= mreq_addr;
    dbg_mem_write <= mreq_write;
    dbg_mem_rdata <= sdram_do;
    dbg_mem_wdata <= mreq_wdata(7 downto 0);

    ------------------------------------------------------------------------
    -- Reset prompt after a menu load (see header). The box waits until the
    -- load stream has been quiet for a while, so it appears once the file
    -- is in, and a button that is still down from the menu does not count:
    -- A and B must both be released before an answer is taken.
    ------------------------------------------------------------------------
    btn_a <= not joy1_n(4);   -- A = fire
    btn_b <= key_return;      -- B = Return

    prompt : process(clk_core)
    begin
        if rising_edge(clk_core) then
            load_ask_d  <= load_ask;
            reset_req_i <= '0';
            if disk_ld_en = '1' or cart_ld_en = '1' then
                pr_quiet <= (others => '1');
            elsif pr_quiet /= 0 then
                pr_quiet <= pr_quiet - 1;
            end if;

            if (btn_a or btn_b) = '0' then
                pr_hold <= '0';
            end if;

            if reset_n = '0' then
                pr_state <= PR_IDLE;              -- any reset ends the question
            elsif load_ask = '1' and load_ask_d = '0' then
                pr_state <= PR_WAIT;
                pr_quiet <= (others => '1');
            else
                case pr_state is
                when PR_WAIT =>
                    if pr_quiet = 0 then
                        pr_state  <= PR_SHOW;
                        pr_btn_ok <= '0';
                    end if;
                when PR_SHOW =>
                    if disk_ld_en = '1' or cart_ld_en = '1' then
                        pr_state <= PR_WAIT;      -- still loading after all
                    elsif pr_btn_ok = '0' then
                        if (btn_a or btn_b) = '0' then
                            pr_btn_ok <= '1';
                        end if;
                    elsif btn_a = '1' then
                        reset_req_i <= '1';
                        pr_hold  <= '1';
                        pr_state <= PR_IDLE;
                    elsif btn_b = '1' then
                        pr_hold  <= '1';
                        pr_state <= PR_IDLE;
                    end if;
                when others =>
                    null;
                end case;
            end if;
        end if;
    end process;
    prompt_on  <= '1' when pr_state = PR_SHOW else '0';
    reset_req  <= reset_req_i;
    dbg_prompt <= prompt_on;

    -- A and B belong to the prompt while it is up (and until released)
    joy1_eff       <= (joy1_n(4) or prompt_on or pr_hold) & joy1_n(3 downto 0);
    key_return_eff <= key_return and not (prompt_on or pr_hold);

    -- activity flags: hold each block on screen long enough to be seen
    act : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if disk_act_i = '1' or fl_active = '1' then   -- SIO or fast XEX load
                d_stretch <= (others => '1');
            elsif d_stretch /= 0 then
                d_stretch <= d_stretch - 1;
            end if;
            if sio_command_w = '0' then                 -- command line asserted
                s_stretch <= (others => '1');
            elsif s_stretch /= 0 then
                s_stretch <= s_stretch - 1;
            end if;
            h_off_s <= unsigned(h_pos);                 -- quasi-static slider
        end if;
    end process;
    d_on <= '1' when d_stretch /= 0 else '0';
    s_on <= '1' when s_stretch /= 0 else '0';

    capture : process(clk_core)
        -- activity blocks: 7x9 filled squares with a 5x7 glyph, bottom-left
        -- (rows 226..234; "D" cols 8..14 green, "S" cols 18..24 white)
        variable gby   : unsigned(7 downto 0);
        variable grow  : unsigned(2 downto 0);
        variable in_gy : boolean;
        variable d_box, s_box : boolean;
        variable dbx, sbx : unsigned(8 downto 0);
        variable pix : std_logic_vector(7 downto 0);
        -- reset prompt box: cols 88..263, rows 100..139 (centred in the
        -- 352x240 capture), 2-pixel white frame, text lines at rows 108 and
        -- 124, 160 pixels wide from col 96
        variable tx : unsigned(8 downto 0);
        variable ty : unsigned(7 downto 0);
    begin
        if rising_edge(clk_core) then
            de_d  <= de_in;
            sof_d <= core_sof;
            lb_we <= '0';
            if (core_sof and not sof_d) = '1' then
                wrow <= (others => '0');
                wcol <= (others => '0');
                acol <= (others => '0');
                sof_tog <= not sof_tog;
            elsif (de_d and not de_in) = '1' then       -- end of active line
                if wrow /= SRC_LINES-1 then
                    wrow <= wrow + 1;
                end if;
                wcol <= (others => '0');
                acol <= (others => '0');
            elsif (core_pixce and de_in) = '1' then
                -- skip h_off leading pixels (horizontal position slider),
                -- then capture SRC_COLS columns
                if acol >= ("00" & h_off_s) and wcol < SRC_COLS then
                    pix := core_colour;
                    gby   := wrow - 226;
                    grow  := gby(2 downto 0) - 1;
                    in_gy := (gby >= 1) and (gby <= 7);
                    d_box := d_on = '1' and wrow >= 226 and wrow <= 234
                             and wcol >= 8 and wcol <= 14;
                    s_box := s_on = '1' and wrow >= 226 and wrow <= 234
                             and wcol >= 18 and wcol <= 24;
                    if d_box then
                        dbx := wcol - 8;
                        pix := x"CA";                              -- green
                        if in_gy and dbx >= 1 and dbx <= 5 then
                            if glyph_D(grow)(to_integer(dbx) - 1) = '1' then
                                pix := x"00";                      -- ink
                            end if;
                        end if;
                    elsif s_box then
                        sbx := wcol - 18;
                        pix := x"0F";                              -- white
                        if in_gy and sbx >= 1 and sbx <= 5 then
                            if glyph_S(grow)(to_integer(sbx) - 1) = '1' then
                                pix := x"00";
                            end if;
                        end if;
                    end if;
                    if prompt_on = '1' and wrow >= 100 and wrow <= 139 and
                       wcol >= 88 and wcol <= 263 then
                        if wrow <= 101 or wrow >= 138 or wcol <= 89 or wcol >= 262 then
                            pix := x"0F";                          -- frame
                        else
                            pix := x"82";                          -- dark blue
                            tx := wcol - 96;
                            if wcol >= 96 and wcol <= 255 then
                                if wrow >= 108 and wrow <= 115 then
                                    ty := wrow - 108;
                                    if OSD_TEXT(to_integer(ty))(to_integer(tx)) = '1' then
                                        pix := x"0F";
                                    end if;
                                elsif wrow >= 124 and wrow <= 131 then
                                    ty := wrow - 116;              -- rows 8..15
                                    if OSD_TEXT(to_integer(ty))(to_integer(tx)) = '1' then
                                        pix := x"0F";
                                    end if;
                                end if;
                            end if;
                        end if;
                    end if;
                    lb_wdata <= pix;
                    lb_waddr <= wrow(2 downto 0) & wcol;
                    lb_we    <= '1';
                    wcol     <= wcol + 1;
                end if;
                acol <= acol + 1;
            end if;
        end if;
    end process;

    lb_write : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if lb_we = '1' then
                linebuf(to_integer(lb_waddr)) <= lb_wdata;
            end if;
        end if;
    end process;

    -- SOF toggle CDC into clk_vid
    process(clk_vid)
    begin
        if rising_edge(clk_vid) then
            sof_sync <= sof_sync(1 downto 0) & sof_tog;
        end if;
    end process;
    sof_pix <= sof_sync(2) xor sof_sync(1);

    -- free-running h, SOF-genlocked v. Unlike the Tang scandoubler (which had
    -- to reset vy immediately because its SOF phase could drift), clk_vid here
    -- is exactly clk_core/4 from the same PLL, so SOF lands at a fixed phase
    -- every frame and a line-boundary reset is stable — and it guarantees the
    -- vy=0/hx=0 VS pulse is always emitted.
    raster : process(clk_vid)
    begin
        if rising_edge(clk_vid) then
            if hx = H_TOT-1 then
                hx <= (others => '0');
                if sof_seen = '1' or vy >= V_TOT_SAFETY then
                    vy <= (others => '0');
                else
                    vy <= vy + 1;
                end if;
                sof_seen <= '0';
            else
                hx <= hx + 1;
            end if;
            -- set AFTER the wrap-clear so a SOF landing on the wrap cycle is
            -- not lost (it then takes effect at the next line boundary)
            if sof_pix = '1' then
                sof_seen <= '1';
            end if;
        end if;
    end process;

    -- readout pipeline: raddr(T) -> code_q(T+1) -> palette+outreg(T+2)
    readout : process(clk_vid)
        variable in_pic : std_logic;
        variable src_col : unsigned(8 downto 0);
        variable src_row : unsigned(8 downto 0);
    begin
        if rising_edge(clk_vid) then
            -- stage 0: address
            src_col := hx - H_BP;
            -- first output line follows the machine standard (quasi-static;
            -- clk_vid is clk_core/4 from the same PLL)
            if pal = '1' then
                v_pic_top_r <= to_unsigned(V_PIC_TOP + V_PIC_TOP_PAL_EXTRA, 9);
            else
                v_pic_top_r <= to_unsigned(V_PIC_TOP, 9);
            end if;
            src_row := vy - v_pic_top_r;
            raddr_r <= src_row(2 downto 0) & src_col;
            if (hx >= H_BP) and (hx < H_BP + H_ACT) and
               (vy >= v_pic_top_r) and (vy < v_pic_top_r + SRC_LINES) then
                in_pic := '1';
            else
                in_pic := '0';
            end if;
            de_s1 <= in_pic;
            if hx = 3 then hs_s1 <= '1'; else hs_s1 <= '0'; end if;
            if (hx = 0) and (vy = 0) then vs_s1 <= '1'; else vs_s1 <= '0'; end if;

            -- stage 1: BRAM read
            code_q <= linebuf(to_integer(raddr_r));
            de_s2 <= de_s1; hs_s2 <= hs_s1; vs_s2 <= vs_s1;

            -- stage 2: palette + output register
            if de_s2 = '1' then
                video_r <= pal_r;
                video_g <= pal_g;
                video_b <= pal_b;
            else
                video_r <= (others => '0');
                video_g <= (others => '0');
                video_b <= (others => '0');
            end if;
            video_de <= de_s2;
            video_hs <= hs_s2;
            video_vs <= vs_s2;
        end if;
    end process;

    palette : entity work.gtia_palette
    port map (
        ATARI_COLOUR => code_q,
        PAL          => pal,
        R_next       => pal_r,
        G_next       => pal_g,
        B_next       => pal_b
    );

    ------------------------------------------------------------------------
    -- Virtual keyboard (POKEY matrix: index = NOT scan, response(0) low = hit)
    ------------------------------------------------------------------------
    vkeys_gen : process(key_return_eff, key_space)
        variable v : std_logic_vector(63 downto 0);
    begin
        v := (others => '0');
        v(12) := key_return_eff;   -- Atari matrix bit 12 = Return
        v(33) := key_space;    -- Atari matrix bit 33 = Space
        vkeys <= v;
    end process;

    keyboard_response(0) <= not vkeys(to_integer(unsigned(not keyboard_scan)));
    keyboard_response(1) <= '1';  -- no shift/control/break

    ------------------------------------------------------------------------
    -- COLDST poke on every reset assertion (RAM port is free: the core is
    -- held and the ROM/cart loaders never touch main RAM)
    ------------------------------------------------------------------------
    cold_poke : process(clk_core)
    begin
        if rising_edge(clk_core) then
            reset_n_d <= reset_n;
            cold_wr <= '0';
            if reset_n = '0' and reset_n_d = '1' then
                cold_cnt <= (others => '1');
            elsif cold_cnt /= 0 then
                cold_cnt <= cold_cnt - 1;
                if cold_cnt = 1 then
                    cold_wr <= '1';
                end if;
            end if;
        end if;
    end process;

    ------------------------------------------------------------------------
    -- Boot behaviour: with boot_basic = '0', hold CONSOL_OPTION for the boot
    -- window after every reset so the XL OS disables BASIC (self-test when
    -- no cartridge, direct cart start otherwise). The user's own Option
    -- button still works at any time.
    ------------------------------------------------------------------------
    boot_opt : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if reset_n = '0' then
                boot_opt_cnt <= (others => '1');
            elsif boot_opt_cnt /= 0 then
                boot_opt_cnt <= boot_opt_cnt - 1;
            end if;
        end if;
    end process;

    -- Suppress the Option hold when a disk is mounted with no cartridge:
    -- BASIC must stay mapped for AltirraOS to attempt the disk boot (its
    -- gate is the $BFFD flag byte, and Altirra BASIC's requests disk boot).
    -- The XEX virtual-disk loader disables BASIC itself once running.
    consol_option_eff <= consol_option or
                         (not boot_basic and not (disk_mounted and not cart_present))
                             when boot_opt_cnt /= 0 else
                         consol_option;
    cart_present <= '0' when cart_mode = x"00" else '1';

    ------------------------------------------------------------------------
    -- SIO disk server: serves the PSRAM-resident ATR/XEX on D1:
    ------------------------------------------------------------------------
    disk : entity work.sio_disk_server
    generic map ( CLK_HZ => 28687500 )
    port map (
        clk     => clk_core,
        reset_n => reset_n,          -- FSM+serial reset with the Atari; the
                                     -- load queue and mount parse are reset-free
                                     -- (APF streams while reset is held)

        pokey_enable => enable_179,
        sio_command  => sio_command_w,
        sio_txd      => sio_txd_w,
        sio_clock    => sio_clock_w,
        sio_rxd      => sio_rxd_w,

        ld_en   => disk_ld_en,
        ld_addr => disk_ld_addr,
        ld_data => disk_ld_data,
        detach  => disk_detach,

        size_exact => disk_size,
        size_tog   => disk_size_tog,

        st_req   => sio_req,
        st_we    => sio_we,
        st_addr  => sio_saddr,
        st_wdata => sio_swdata,
        st_be    => sio_sbe,
        st_rdata => st_rdata,
        st_ack   => sio_ack,

        disk_act => disk_act_i,

        dbg_cmd_ready => dbg_sio_cmd_ready,
        dbg_cmd_bytes => dbg_sio_cmd_bytes,
        dbg_tx_pulse  => dbg_sio_tx_pulse,
        dbg_tx_data   => dbg_sio_tx_data,
        dbg_mounted   => sio_mounted_i,
        file_size_o   => sio_file_size
    );
    sio_is_xex <= sio_mounted_i(1);
    dbg_sio_mounted <= sio_mounted_i;
    disk_mounted <= sio_mounted_i(3);
    disk_act <= disk_act_i;
    dbg_sio_lines <= sio_command_w & sio_txd_w & sio_rxd_w & enable_179;

    ------------------------------------------------------------------------
    -- The Atari core (generics as proven on the Tang Nano build)
    ------------------------------------------------------------------------
    core : entity work.atari800core_simple_sdram
    generic map (
        cycle_length => 16,
        video_bits   => 8,
        palette      => 0,   -- raw GTIA colour code on VIDEO_B
        internal_rom => 0,
        internal_ram => 0,
        low_memory   => 0,
        covox        => 1
    )
    port map (
        CLK     => clk_core,
        RESET_N => reset_n,

        VIDEO_VS => core_vs,
        VIDEO_HS => core_hs,
        VIDEO_CS => open,
        VIDEO_B  => core_colour,
        VIDEO_G  => open,
        VIDEO_R  => open,
        VIDEO_BLANK => core_blank,
        VIDEO_PIXCE => core_pixce,
        VIDEO_BURST => open,
        VIDEO_START_OF_FIELD => core_sof,
        VIDEO_ODD_LINE => open,
        interlace_field => open,
        interlace => open,
        interlace_enable => '0',
        HBLANK => open,
        VBLANK => open,

        STEREO  => stereo,
        AUDIO_L => audio_l,
        AUDIO_R => audio_r,

        JOY1_n => joy1_eff,
        JOY2_n => joy2_n,
        JOY3_n => "11111",
        JOY4_n => "11111",

        KEYBOARD_RESPONSE => keyboard_response,
        KEYBOARD_SCAN     => keyboard_scan,

        SIO_COMMAND => sio_command_w,
        SIO_RXD     => sio_rxd_w,
        SIO_TXD     => sio_txd_w,
        SIO_CLOCK   => sio_clock_w,
        SIO_CLOCK_IN => '1',
        SIO_PROC    => '1',
        SIO_IRQ     => '1',
        SIO_MOTOR   => open,
        TAPE_AUDIO  => x"00",
        ENABLE_179_EARLY => enable_179,
        PORTA_OUT_EXP => open,

        CONSOL_OPTION => consol_option_eff,
        CONSOL_SELECT => consol_select,
        CONSOL_START  => consol_start,

        SDRAM_REQUEST          => sdram_request,
        SDRAM_REQUEST_COMPLETE => sdram_complete,
        SDRAM_READ_ENABLE      => sdram_read_en,
        SDRAM_WRITE_ENABLE     => sdram_write_en,
        SDRAM_ADDR             => sdram_addr,
        SDRAM_DO               => sdram_do,
        SDRAM_DI               => sdram_di,
        SDRAM_32BIT_WRITE_ENABLE => sdram_we32,
        SDRAM_16BIT_WRITE_ENABLE => sdram_we16,
        SDRAM_8BIT_WRITE_ENABLE  => sdram_we8,
        SDRAM_REFRESH            => open,

        DMA_FETCH => '0',
        DMA_READ_ENABLE => '0',
        DMA_32BIT_WRITE_ENABLE => '0',
        DMA_16BIT_WRITE_ENABLE => '0',
        DMA_8BIT_WRITE_ENABLE => '0',
        DMA_ADDR => (others => '0'),
        DMA_WRITE_DATA => (others => '0'),
        MEMORY_READY_DMA => open,
        DMA_MEMORY_DATA => open,

        RAM_SELECT   => ram_select_r,   -- from ram_size (Core Settings)
        PAL          => pal,     -- 0 = NTSC, 1 = PAL
        CLIP_SIDES   => '0',
        RESET_RNMI   => '0',
        ATARI800MODE => '0',     -- XL/XE
        PBI_ROM_MODE => '0',
        XEX_LOADER_MODE => '0',
        RTC => (others => '0'),
        VBXE_SWITCH => '0',
        VBXE_REG_BASE => '0',
        VBXE_NTSC_FIX => '0',
        VBXE_PALETTE_RGB => "000",
        VBXE_PALETTE_INDEX => (others => '0'),
        VBXE_PALETTE_COLOR => (others => '0'),

        HALT => '0',
        THROTTLE_COUNT_6502 => "000000",  -- true 1x speed
        emulated_cartridge_select  => cart_mode,
        emulated_cartridge2_select => x"00",
        EMU_FLASH_REQUEST => open,
        EMU_FLASH_SLAVE   => open,
        freezer_enable    => '0',
        freezer_activate  => '0'
    );

end rtl;
