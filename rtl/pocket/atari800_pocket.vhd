---------------------------------------------------------------------------
-- atari800_pocket — Analogue Pocket wrapper around atari800core_simple_sdram
--
-- Everything risky lives here so it is GHDL-simulatable (the Verilog side,
-- core_top.v, stays thin: PLL, APF bridge, data_loader byte streams, I2S).
--
-- Contains:
--  * atari800core_simple_sdram (Mark Watson core, cycle_length=16, NTSC,
--    palette=0 => raw GTIA colour code on VIDEO_B)
--  * BRAM memory server on the core's SDRAM_* handshake (v1: all-BRAM)
--      0x000000-0x01FFFF  main RAM 128 KB   (RAM_SELECT = "001")
--      0x1F0000-0x1F1FFF  BASIC ROM  8 KB
--      0x1F4000-0x1F7FFF  OS ROM    16 KB   (XL mode)
--      0x400000-0x40FFFF  cartridge 64 KB   (addr[24:22] = "010")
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
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.default_roms_pkg.all;

entity atari800_pocket is
generic (
    -- first active output line (lines after start-of-field); must trail the
    -- capture write row by <8 lines. Verified in sim: first active Atari line
    -- is measured by the testbench; keep V_PIC_TOP = that + ~4.
    V_PIC_TOP : integer := 20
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

    disk_act : out std_logic;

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
    dbg_mem_wdata : out std_logic_vector(7 downto 0)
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
    -- os_lane_t (16 KB) / basic_lane_t (8 KB) come from default_roms_pkg
    type cart_lane_t  is array (0 to 16383) of std_logic_vector(7 downto 0); -- 64 KB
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
    signal cart0 : cart_lane_t := (others => (others => '0'));
    signal cart1 : cart_lane_t := (others => (others => '0'));
    signal cart2 : cart_lane_t := (others => (others => '0'));
    signal cart3 : cart_lane_t := (others => (others => '0'));

    -- registered read data per bank (lane-wide)
    signal ram_q, os_q, basic_q, cart_q : std_logic_vector(31 downto 0);
    signal mem_word : std_logic_vector(31 downto 0);

    -- bank select of the in-flight transaction
    signal sel_ram, sel_os, sel_basic, sel_cart : std_logic;

    -- cartridge stream parser
    signal cart_hdr        : std_logic_vector(31 downto 0) := (others => '0'); -- bytes 0..3
    signal cart_car_type   : unsigned(7 downto 0) := (others => '0');          -- byte 7
    signal cart_is_car     : std_logic := '0';
    signal cart_max_addr   : unsigned(16 downto 0) := (others => '0');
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
    signal wrow             : unsigned(7 downto 0) := (others => '0');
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
    constant V_TOT_SAFETY : integer := 280; -- wrap guard if a SOF is dropped
    signal sof_sync : std_logic_vector(2 downto 0) := (others => '0');
    signal sof_pix  : std_logic;
    signal sof_seen : std_logic := '0';
    signal hx : unsigned(8 downto 0) := (others => '0');
    signal vy : unsigned(8 downto 0) := (others => '0');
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
        -- CAR type -> core emulated_cartridge_select (subset that fits the
        -- 64 KB v1 window; mirrors firmware car_type_map)
        case to_integer(t) is
            when 1      => return x"01"; -- standard 8K
            when 2      => return x"21"; -- standard 16K
            when 8      => return x"0D"; -- Williams 64K
            when 11     => return x"08"; -- SpartaDOS X 64K
            when 12     => return x"30"; -- XEGS 32K
            when 13     => return x"31"; -- XEGS 64K
            when 15     => return x"04"; -- OSS one chip 16K
            when 21     => return x"14"; -- right slot 8K
            when 26     => return x"28"; -- MegaCart 16K
            when 27     => return x"29"; -- MegaCart 32K
            when 28     => return x"2A"; -- MegaCart 64K
            when 33     => return x"38"; -- switchable XEGS 32K
            when 34     => return x"39"; -- switchable XEGS 64K
            when 39     => return x"40"; -- Phoenix 8K
            when 44     => return x"0B"; -- OSS 8K
            when others => return x"00"; -- unsupported -> no cart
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
            else
                mreq_stage <= mreq_stage + 1;
                -- deliver at ~6 cycles to match the SDRAM controller timing
                -- the core was proven against on the Tang Nano
                if mreq_stage = "100" then
                    sdram_complete <= '1';
                    mreq_pending   <= '0';
                end if;
            end if;
        end if;
    end process;

    sel_ram   <= '1' when unsigned(mreq_addr) < to_unsigned(131072, 25) else '0';
    sel_basic <= '1' when mreq_addr(24 downto 13) = "000011111000" else '0';           -- 0x1F0000
    sel_os    <= '1' when mreq_addr(24 downto 14) = "00001111101"  else '0';           -- 0x1F4000
    sel_cart  <= '1' when mreq_addr(24 downto 22) = "010"          else '0';           -- 0x400000+

    -- read mux (registered lane data, valid at mreq_stage=01)
    mem_word <= ram_q   when sel_ram   = '1' else
                basic_q when sel_basic = '1' else
                os_q    when sel_os    = '1' else
                cart_q  when sel_cart  = '1' else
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
        variable widx_cart  : integer range 0 to 16383;
        variable lane       : integer range 0 to 3;
        variable l_addr_eff : unsigned(16 downto 0);
        variable l_write    : std_logic;
    begin
        if rising_edge(clk_core) then
            core_wr := mreq_pending and mreq_write;
            -- during-reset loader write (byte lane from stream address)
            l_write    := loader_en and not reset_n;
            l_addr_eff := unsigned(loader_addr);
            if loader_region = "10" and cart_is_car = '1' then
                l_addr_eff := unsigned(loader_addr) - 16;   -- strip CAR header
            end if;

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

            -- cartridge: loader region 10 writes (CAR header stripped); the
            -- core also writes for bank-switch mappers with RAM (rare; allow)
            if l_write = '1' and loader_region = "10" then
                if cart_is_car = '0' or unsigned(loader_addr) >= 16 then
                    widx_cart := to_integer(l_addr_eff(15 downto 2));
                    lane      := to_integer(l_addr_eff(1 downto 0));
                    case lane is
                        when 0 => cart0(widx_cart) <= loader_data;
                        when 1 => cart1(widx_cart) <= loader_data;
                        when 2 => cart2(widx_cart) <= loader_data;
                        when 3 => cart3(widx_cart) <= loader_data;
                    end case;
                end if;
            elsif core_wr = '1' and sel_cart = '1' and mreq_stage = "000" then
                widx_cart := to_integer(unsigned(mreq_addr(15 downto 2)));
                if mreq_wmask(0) = '1' then cart0(widx_cart) <= mreq_wdata(7 downto 0);   end if;
                if mreq_wmask(1) = '1' then cart1(widx_cart) <= mreq_wdata(15 downto 8);  end if;
                if mreq_wmask(2) = '1' then cart2(widx_cart) <= mreq_wdata(23 downto 16); end if;
                if mreq_wmask(3) = '1' then cart3(widx_cart) <= mreq_wdata(31 downto 24); end if;
            end if;
            cart_q(7 downto 0)   <= cart0(to_integer(unsigned(mreq_addr(15 downto 2))));
            cart_q(15 downto 8)  <= cart1(to_integer(unsigned(mreq_addr(15 downto 2))));
            cart_q(23 downto 16) <= cart2(to_integer(unsigned(mreq_addr(15 downto 2))));
            cart_q(31 downto 24) <= cart3(to_integer(unsigned(mreq_addr(15 downto 2))));
        end if;
    end process;

    ------------------------------------------------------------------------
    -- Cartridge stream parser (clk_core, active while reset held)
    ------------------------------------------------------------------------
    cart_parse : process(clk_core)
        variable a : unsigned(16 downto 0);
    begin
        if rising_edge(clk_core) then
            if (loader_en and not reset_n) = '1' and loader_region = "10" then
                a := unsigned(loader_addr);
                cart_seen_data <= '1';
                if a = 0 then
                    -- new cart stream begins: reset parse state
                    cart_hdr(31 downto 24) <= loader_data;
                    cart_is_car   <= '0';
                    cart_max_addr <= (others => '0');
                elsif a = 1 then cart_hdr(23 downto 16) <= loader_data;
                elsif a = 2 then cart_hdr(15 downto 8)  <= loader_data;
                elsif a = 3 then
                    if cart_hdr(31 downto 8) = x"434152" and loader_data = x"54" then -- "CART"
                        cart_is_car <= '1';
                    end if;
                elsif a = 7 and cart_is_car = '1' then
                    cart_car_type <= unsigned(loader_data);  -- type bytes 4..7 BE; types < 256
                end if;
                if a > cart_max_addr then
                    cart_max_addr <= a;
                end if;
            end if;

            -- latch mapper mode while in reset (stable long before release)
            if reset_n = '0' then
                if cart_seen_data = '0' then
                    cart_mode <= x"00";                       -- no cartridge
                elsif cart_is_car = '1' then
                    cart_mode <= car_mode_lut(cart_car_type);
                else
                    -- raw .rom: size = max addr + 1
                    case to_integer(cart_max_addr) is
                        when 2047   => cart_mode <= x"16";    -- 2K
                        when 4095   => cart_mode <= x"17";    -- 4K
                        when 8191   => cart_mode <= x"01";    -- 8K
                        when 16383  => cart_mode <= x"21";    -- 16K
                        when others => cart_mode <= x"00";
                    end case;
                end if;
            end if;
        end if;
    end process;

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

    capture : process(clk_core)
    begin
        if rising_edge(clk_core) then
            de_d  <= de_in;
            sof_d <= core_sof;
            lb_we <= '0';
            if (core_sof and not sof_d) = '1' then
                wrow <= (others => '0');
                wcol <= (others => '0');
                sof_tog <= not sof_tog;
            elsif (de_d and not de_in) = '1' then       -- end of active line
                if wrow /= SRC_LINES-1 then
                    wrow <= wrow + 1;
                end if;
                wcol <= (others => '0');
            elsif (core_pixce and de_in) = '1' then
                if wcol < SRC_COLS then
                    lb_wdata <= core_colour;
                    lb_waddr <= wrow(2 downto 0) & wcol;
                    lb_we    <= '1';
                    wcol     <= wcol + 1;
                end if;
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
            src_row := vy - V_PIC_TOP;
            raddr_r <= src_row(2 downto 0) & src_col;
            if (hx >= H_BP) and (hx < H_BP + H_ACT) and
               (vy >= V_PIC_TOP) and (vy < V_PIC_TOP + SRC_LINES) then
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
        PAL          => '0',
        R_next       => pal_r,
        G_next       => pal_g,
        B_next       => pal_b
    );

    ------------------------------------------------------------------------
    -- Virtual keyboard (POKEY matrix: index = NOT scan, response(0) low = hit)
    ------------------------------------------------------------------------
    vkeys_gen : process(key_return, key_space)
        variable v : std_logic_vector(63 downto 0);
    begin
        v := (others => '0');
        v(12) := key_return;   -- Atari matrix bit 12 = Return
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

        size_exact => disk_size,
        size_tog   => disk_size_tog,

        st_req   => st_req,
        st_we    => st_we,
        st_addr  => st_addr,
        st_wdata => st_wdata,
        st_be    => st_be,
        st_rdata => st_rdata,
        st_ack   => st_ack,

        disk_act => disk_act,

        dbg_cmd_ready => dbg_sio_cmd_ready,
        dbg_cmd_bytes => dbg_sio_cmd_bytes,
        dbg_tx_pulse  => dbg_sio_tx_pulse,
        dbg_tx_data   => dbg_sio_tx_data,
        dbg_mounted   => sio_mounted_i
    );
    dbg_sio_mounted <= sio_mounted_i;
    disk_mounted <= sio_mounted_i(3);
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

        STEREO  => '0',
        AUDIO_L => audio_l,
        AUDIO_R => audio_r,

        JOY1_n => joy1_n,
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

        RAM_SELECT   => "001",   -- 128 KB
        PAL          => '0',     -- NTSC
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
