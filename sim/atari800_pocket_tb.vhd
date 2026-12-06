---------------------------------------------------------------------------
-- Testbench for atari800_pocket (mimics real APF stimulus)
--
-- 1. Streams a synthetic 16 KB "OS ROM" through the loader port while the
--    Atari is held in reset (exactly how APF data slots arrive), plus an
--    8 KB dummy BASIC. The synthetic OS is a 6502 loop:
--        C000: LDX #$00
--        C002: STX $D01A   ; GTIA COLBK (background colour)
--        C005: E8          ; INX
--        C006: JMP $C002
--    so the visible background colour cycles continuously -> proves reset
--    vector fetch (OS BRAM reads), RAM-less execution, hardware-register
--    writes, and gives every video frame a different, nonzero colour set.
-- 2. Releases reset, runs N frames.
-- 3. Verifies numerically (asserts, plus PPM dumps for inspection):
--    - output raster geometry: VS-to-VS = 456*262 clk_vid, 352 DE pixels
--      per line, 240 DE lines per frame
--    - capture alignment: reports the Atari line (after SOF) of the first
--      captured active line, to validate/tune V_PIC_TOP
--    - the picture is non-black and changes between consecutive frames
--    - genlock margin: the readout must start a captured row 1..7 lines
--      after the capture side finished it (8-line ring buffer)
-- 4. Stereo/PAL options (PAL_MODE, STEREO_MODE generics): the synthetic OS
--    first writes AUDC1 = $1F (volume-only, vol 15) to $D211, which is the
--    second POKEY when stereo is on and a mirror of the first one when off.
--    The audio check expects R /= L (stereo) or R = L, both loud (mono).
-- 5. Test programs (TEST_PROG generic; the reset entry jumps there before
--    the colour loop, results land in $0600-$0613 and are checked at the end):
--    1 = extended RAM: writes a distinct value to both ends of every bank of
--        the RAM_SIZE mode through PORTB, reads them all back, checks that
--        main memory at $4000 survived. Banks above 128 KB go through the
--        xr_* port into a behavioral PSRAM with XRAM_LAT cycles of latency.
--    2 = stereo POKEY detection, four common ways: SKCTL init + RANDOM,
--        timer IRQ status (IRQST), a real CPU IRQ from the $D21x timer, and
--        the CHAONG intro's check (POKEY1 held in init, RANDOM1 stuck).
--    3 = fast XEX load: DISK_FILE is a .xex (run_sim.sh builds one with
--        make_test_xex.py); a stand-in for the OS disk boot copies the
--        generated boot loader to $0700 and JSRs $0706, the loader pulls the
--        file through the core's fast port, and the loaded program checks
--        its data, its INITAD call and the port pause, then reports in
--        $0600-$0603. The START/DONE command writes time the load.
--    4 = reset prompt: load_ask pulses as core_top does after a menu load.
--        The box must appear once the load stream is quiet (the wait is
--        shortened here), an A that is still down from the menu must not
--        answer it, A after a release must request a reset, B must close it
--        without one. The box stays up across frame 1 (frame1.ppm).
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.xex_loader_pkg.all;

entity atari800_pocket_tb is
generic (
    RUN_FRAMES : integer := 3;
    EMBEDDED_BOOT : integer := 0;  -- 1: skip loader streaming, boot the
                                   -- built-in AltirraOS/BASIC images
    DISK_FILE : string := "";      -- ATR/XEX image streamed into the disk
                                   -- slot + behavioral PSRAM before boot
    PAL_MODE : integer := 0;       -- 1: PAL machine (312 lines)
    STEREO_MODE : integer := 0;    -- 1: second POKEY at $D210
    RAM_SIZE : integer := 1;       -- RAM_SELECT code (1 = 128K ... 6 = 1088K)
    TEST_PROG : integer := 0;      -- 0 colour loop, 1 RAM banks, 2 stereo
                                   -- detect, 3 fast XEX load (needs DISK_FILE),
                                   -- 4 reset prompt
    XRAM_LAT : integer := 8        -- extended-RAM PSRAM latency, clk_core cycles
                                   -- (core_top glue + psram.sv at 28.6875 MHz)
);
end atari800_pocket_tb;

architecture sim of atari800_pocket_tb is
    constant TCLK : time := 34.858 ns;         -- 28.6875 MHz

    signal clk_core : std_logic := '0';
    signal clk_vid  : std_logic := '0';
    signal reset_n  : std_logic := '0';

    signal loader_en     : std_logic := '0';
    signal loader_region : std_logic_vector(1 downto 0) := "00";
    signal loader_addr   : std_logic_vector(16 downto 0) := (others => '0');
    signal loader_data   : std_logic_vector(7 downto 0) := (others => '0');

    signal video_r, video_g, video_b : std_logic_vector(7 downto 0);
    signal video_de, video_hs, video_vs : std_logic;
    signal audio_l, audio_r : std_logic_vector(15 downto 0);
    signal dbg_sof, dbg_blank : std_logic;

    -- disk port + behavioral 512 KB storage (16-bit words)
    signal disk_ld_en   : std_logic := '0';
    signal disk_ld_addr : std_logic_vector(22 downto 0) := (others => '0');
    signal disk_ld_data : std_logic_vector(15 downto 0) := (others => '0');
    signal disk_size    : std_logic_vector(23 downto 0) := (others => '0');
    signal disk_size_tog : std_logic := '0';
    signal st_req, st_we, st_ack : std_logic;
    signal st_addr  : std_logic_vector(21 downto 0);
    signal st_wdata, st_rdata : std_logic_vector(15 downto 0);
    signal st_be    : std_logic_vector(1 downto 0);
    signal disk_act : std_logic;
    signal disk_loaded : boolean := false;
    signal dbg_sio_cmd_ready, dbg_sio_tx_pulse : std_logic;
    signal dbg_sio_cmd_bytes : std_logic_vector(39 downto 0);
    signal dbg_sio_tx_data : std_logic_vector(7 downto 0);
    signal dbg_sio_mounted : std_logic_vector(3 downto 0);
    signal dbg_sio_lines : std_logic_vector(3 downto 0);
    signal dbg_mem_done, dbg_mem_write : std_logic;
    signal dbg_mem_addr  : std_logic_vector(24 downto 0);
    signal dbg_mem_rdata : std_logic_vector(31 downto 0);
    signal dbg_mem_wdata : std_logic_vector(7 downto 0);

    function hex(v : std_logic_vector) return string is
        constant tab : string(1 to 16) := "0123456789ABCDEF";
        constant n : integer := (v'length + 3) / 4;
        variable padded : std_logic_vector(n*4 - 1 downto 0) := (others => '0');
        variable s : string(1 to n);
    begin
        padded(v'length - 1 downto 0) := v;
        for i in 0 to n-1 loop
            s(n-i) := tab(to_integer(unsigned(padded(i*4+3 downto i*4))) + 1);
        end loop;
        return s;
    end function;

    signal done : boolean := false;

    signal pal_in, stereo_in : std_logic;
    signal ram_size_in : std_logic_vector(2 downto 0);
    -- extended RAM port + behavioral second PSRAM
    signal xr_req, xr_we, xr_ack : std_logic := '0';
    signal xr_addr  : std_logic_vector(21 downto 0);
    signal xr_wdata, xr_rdata : std_logic_vector(15 downto 0) := (others => '0');
    signal xr_be    : std_logic_vector(1 downto 0);
    signal xr_count : integer := 0;
    -- reset prompt (TEST_PROG 4)
    signal tb_joy1_n : std_logic_vector(4 downto 0) := "11111";
    signal tb_key_return : std_logic := '0';
    signal load_ask, reset_req, dbg_prompt : std_logic := '0';
    signal reset_req_count : integer := 0;
    -- capture side: Atari line (after SOF) of the first active pixel
    signal cap_first_line : integer := -1;
    -- expected output frame length in clk_vid cycles
    function lines_per_field return integer is
    begin
        if PAL_MODE = 1 then return 312; else return 262; end if;
    end function;
    constant VS_PERIOD : integer := 456 * lines_per_field;

    type byte_arr is array (natural range <>) of std_logic_vector(7 downto 0);

    -- IRQ/NMI handler at $C010: ack both POKEYs' IRQEN, count in $0620
    constant IRQ_HANDLER : byte_arr := (
        x"48",                  -- PHA
        x"A9", x"00",           -- LDA #$00
        x"8D", x"0E", x"D2",    -- STA $D20E   IRQEN1 = 0
        x"8D", x"1E", x"D2",    -- STA $D21E   IRQEN2 = 0
        x"EE", x"20", x"06",    -- INC $0620
        x"68",                  -- PLA
        x"40");                 -- RTI

    -- TEST_PROG 1 at $C100: extended RAM banks. Bank count at $C1FF, PORTB
    -- value per bank at $C200,X (bit 0 = 1 keeps the OS ROM in).
    constant RAMTEST_PRG : byte_arr := (
        x"A9", x"30", x"8D", x"03", x"D3",  -- C100 LDA #$30 / STA PBCTL (DDR)
        x"A9", x"FF", x"8D", x"01", x"D3",  -- C105 LDA #$FF / STA DDRB (outputs)
        x"A9", x"34", x"8D", x"03", x"D3",  -- C10A LDA #$34 / STA PBCTL (data)
        x"A9", x"FF", x"8D", x"01", x"D3",  -- C10F LDA #$FF / STA PORTB (no bank)
        x"A9", x"5A", x"8D", x"00", x"40",  -- C114 LDA #$5A / STA $4000 (main RAM)
        x"A2", x"00",                       -- C119 LDX #0
        x"BD", x"00", x"C2",                -- C11B wr: LDA $C200,X
        x"8D", x"01", x"D3",                -- C11E     STA PORTB
        x"8A",                              -- C121     TXA
        x"8D", x"00", x"40",                -- C122     STA $4000
        x"49", x"FF",                       -- C125     EOR #$FF
        x"8D", x"FF", x"7F",                -- C127     STA $7FFF
        x"E8",                              -- C12A     INX
        x"EC", x"FF", x"C1",                -- C12B     CPX $C1FF
        x"D0", x"EB",                       -- C12E     BNE wr
        x"A2", x"00",                       -- C130 LDX #0
        x"BD", x"00", x"C2",                -- C132 rd: LDA $C200,X
        x"8D", x"01", x"D3",                -- C135     STA PORTB
        x"8A",                              -- C138     TXA
        x"CD", x"00", x"40",                -- C139     CMP $4000
        x"D0", x"21",                       -- C13C     BNE fail
        x"49", x"FF",                       -- C13E     EOR #$FF
        x"CD", x"FF", x"7F",                -- C140     CMP $7FFF
        x"D0", x"1A",                       -- C143     BNE fail
        x"E8",                              -- C145     INX
        x"EC", x"FF", x"C1",                -- C146     CPX $C1FF
        x"D0", x"E7",                       -- C149     BNE rd
        x"A9", x"FF", x"8D", x"01", x"D3",  -- C14B LDA #$FF / STA PORTB
        x"AD", x"00", x"40",                -- C150 LDA $4000
        x"C9", x"5A",                       -- C153 CMP #$5A
        x"D0", x"08",                       -- C155 BNE fail
        x"A9", x"AA", x"8D", x"00", x"06",  -- C157 LDA #$AA / STA $0600 (pass)
        x"4C", x"00", x"C0",                -- C15C JMP $C000
        x"8E", x"01", x"06",                -- C15F fail: STX $0601
        x"A9", x"55", x"8D", x"00", x"06",  -- C162 LDA #$55 / STA $0600
        x"4C", x"00", x"C0");               -- C167 JMP $C000

    -- TEST_PROG 2 at $C300: stereo detection; $0610/$0611/$0612 = 1 when
    -- the method saw a second POKEY, $0613 = SKSTAT read at $D21F
    constant STTEST_PRG : byte_arr := (
        x"A9", x"03", x"8D", x"0F", x"D2",  -- C300 SKCTL1 = 3
        x"A9", x"00", x"8D", x"1F", x"D2",  -- C305 SKCTL2 = 0 (mono: SKCTL1!)
        x"A2", x"0A",                       -- C30A LDX #10
        x"CA", x"D0", x"FD",                -- C30C DEX / BNE: in init mode the
                                            --      17-bit poly fills with 1s over
                                            --      ~9 cycles before RANDOM sticks
        -- A: does RANDOM of the first POKEY still run?
        x"AD", x"0A", x"D2",                -- C30F LDA RANDOM1
        x"A2", x"08",                       -- C312 LDX #8
        x"CD", x"0A", x"D2",                -- C314 CMP RANDOM1
        x"D0", x"07",                       -- C317 BNE stA
        x"CA",                              -- C319 DEX
        x"D0", x"F8",                       -- C31A BNE C314
        x"A9", x"00",                       -- C31C LDA #0 (mono)
        x"F0", x"02",                       -- C31E BEQ C322
        x"A9", x"01",                       -- C320 stA: LDA #1
        x"8D", x"10", x"06",                -- C322 STA $0610
        x"A9", x"03",                       -- C325 LDA #3
        x"8D", x"1F", x"D2",                -- C327 SKCTL2 = 3
        x"8D", x"0F", x"D2",                -- C32A SKCTL1 = 3
        -- B: timer 1 on $D21x, is IRQST of the first POKEY untouched?
        x"A9", x"00",                       -- C32D LDA #0
        x"8D", x"0E", x"D2",                -- C32F IRQEN1 = 0
        x"8D", x"1E", x"D2",                -- C332 IRQEN2 = 0
        x"8D", x"18", x"D2",                -- C335 AUDCTL2 = 0 (64 kHz)
        x"A9", x"01",                       -- C338 LDA #1
        x"8D", x"10", x"D2",                -- C33A AUDF1(2) = 1
        x"8D", x"1E", x"D2",                -- C33D IRQEN2 = timer 1
        x"8D", x"19", x"D2",                -- C340 STIMER2
        x"A2", x"32",                       -- C343 LDX #50
        x"CA", x"D0", x"FD",                -- C345 DEX / BNE (250 cycles)
        x"AD", x"0E", x"D2",                -- C348 LDA IRQST1
        x"29", x"01",                       -- C34B AND #1 (0 = timer hit POKEY1)
        x"8D", x"11", x"06",                -- C34D STA $0611
        x"A9", x"00",                       -- C350 LDA #0
        x"8D", x"1E", x"D2",                -- C352 IRQEN2 = 0
        x"8D", x"0E", x"D2",                -- C355 IRQEN1 = 0
        -- C: a CPU IRQ from the $D21x timer while IRQEN1 = 0
        x"8D", x"20", x"06",                -- C358 IRQ count $0620 = 0
        x"A9", x"01",                       -- C35B LDA #1
        x"8D", x"1E", x"D2",                -- C35D IRQEN2 = timer 1
        x"A9", x"00",                       -- C360 LDA #0
        x"8D", x"0E", x"D2",                -- C362 IRQEN1 = 0 (mono: undoes it)
        x"8D", x"19", x"D2",                -- C365 STIMER2
        x"58",                              -- C368 CLI
        x"A2", x"32",                       -- C369 LDX #50
        x"CA", x"D0", x"FD",                -- C36B DEX / BNE
        x"78",                              -- C36E SEI
        x"AD", x"20", x"06",                -- C36F LDA $0620
        x"F0", x"02",                       -- C372 BEQ C376
        x"A9", x"01",                       -- C374 LDA #1
        x"8D", x"12", x"06",                -- C376 STA $0612
        x"AD", x"1F", x"D2",                -- C379 LDA SKSTAT2
        x"8D", x"13", x"06",                -- C37C STA $0613
        -- D: the CHAONG intro's check (Slight, 2026), byte for byte: hold
        -- POKEY1 in init, toggle SKCTL2, then RANDOM1 must stay $FF over
        -- 256 reads (on a mono machine $D21F is SKCTL1 and frees it)
        x"A2", x"00",                       -- C37F LDX #0
        x"8E", x"0F", x"D2",                -- C381 STX SKCTL1
        x"8E", x"1F", x"D2",                -- C384 STX SKCTL2
        x"A0", x"03",                       -- C387 LDY #3
        x"8C", x"1F", x"D2",                -- C389 STY SKCTL2
        x"8D", x"0A", x"D4",                -- C38C STA WSYNC
        x"8D", x"0A", x"D4",                -- C38F STA WSYNC
        x"A9", x"FF",                       -- C392 LDA #$FF
        x"2D", x"0A", x"D2",                -- C394 AND RANDOM1
        x"E8",                              -- C397 INX
        x"D0", x"FA",                       -- C398 BNE C394
        x"C9", x"FF",                       -- C39A CMP #$FF
        x"D0", x"01",                       -- C39C BNE C39F
        x"E8",                              -- C39E INX (X = 1: stereo)
        x"8E", x"14", x"06",                -- C39F STX $0614
        x"8D", x"15", x"06",                -- C3A2 STA $0615 (AND of RANDOM1)
        x"A9", x"03", x"8D", x"0F", x"D2",  -- C3A5 SKCTL1 = 3
        x"A9", x"AA", x"8D", x"00", x"06",  -- C3AA done marker
        x"4C", x"00", x"C0");               -- C3AF JMP $C000

    -- TEST_PROG 3 at $C400: stand-in for the OS disk boot of the virtual
    -- XEX boot disk (sectors 1..XEX_BLDCNT -> $0700, then JSR $0706). The
    -- loader image sits in this ROM at $C500.
    constant FASTLD_PRG : byte_arr := (
        x"A2", x"FF", x"9A",                -- C400 LDX #$FF / TXS
        x"A2", x"00",                       -- C403 LDX #0
        x"BD", x"00", x"C5",                -- C405 LDA $C500,X
        x"9D", x"00", x"07",                -- C408 STA $0700,X
        x"E8", x"D0", x"F7",                -- C40B INX / BNE $C405
        x"20", x"06", x"07",                -- C40E JSR $0706 (never returns)
        x"4C", x"11", x"C4");               -- C411 JMP *

    -- banks of the RAM_SELECT mode (above the base 64K) and the PORTB value
    -- that selects bank b for CPU access (bit 4 = 0, OS ROM on, self-test off)
    function bank_count return integer is
    begin
        case RAM_SIZE is
            when 1      => return 4;
            when 2 | 3  => return 16;
            when 4 | 5  => return 32;
            when 6      => return 64;
            when others => return 0;
        end case;
    end function;

    function portb_for(b : integer) return std_logic_vector is
        variable lo2, lo3, hi : unsigned(7 downto 0);
        variable v : unsigned(7 downto 0);
    begin
        lo2 := shift_left(to_unsigned(b mod 4, 8), 2);      -- -> bits 3:2
        lo3 := shift_left(to_unsigned(b mod 8, 8), 1);      -- -> bits 3:1
        case RAM_SIZE is
            when 1 => v := x"E3" or lo2;                                     -- 130XE
            when 2 => v := x"23" or shift_left(to_unsigned(b / 4, 8), 6) or lo2; -- Compy
            when 3 => v := x"83" or shift_left(to_unsigned(b / 4, 8), 5) or lo2; -- Rambo
            when 4 => v := x"21" or shift_left(to_unsigned(b / 8, 8), 6) or lo3; -- Compy
            when 5 => v := x"81" or shift_left(to_unsigned(b / 8, 8), 5) or lo3; -- Rambo
            when 6 => v := x"01" or shift_left(to_unsigned(b / 8, 8), 5) or lo3; -- 1088K
            when others => v := x"FF";
        end case;
        return std_logic_vector(v);
    end function;

    -- high byte of the reset entry's jump: colour loop or a test program
    function entry_hi return std_logic_vector is
    begin
        case TEST_PROG is
            when 1      => return x"C1";
            when 2      => return x"C3";
            when 3      => return x"C4";
            when others => return x"C0";
        end case;
    end function;

    -- synthetic OS ROM byte generator
    function os_byte(i : integer) return std_logic_vector is
    begin
        if i >= 16 and i < 16 + IRQ_HANDLER'length then
            return IRQ_HANDLER(i - 16);
        elsif i >= 16#100# and i < 16#100# + RAMTEST_PRG'length then
            return RAMTEST_PRG(i - 16#100#);
        elsif i = 16#1FF# then
            return std_logic_vector(to_unsigned(bank_count, 8));
        elsif i >= 16#200# and i < 16#200# + bank_count then
            return portb_for(i - 16#200#);
        elsif i >= 16#300# and i < 16#300# + STTEST_PRG'length then
            return STTEST_PRG(i - 16#300#);
        elsif i >= 16#400# and i < 16#400# + FASTLD_PRG'length then
            return FASTLD_PRG(i - 16#400#);
        elsif i >= 16#500# and i < 16#500# + XEX_IMG_SIZE then
            return XEX_LOADER_IMG(i - 16#500#);
        end if;
        case i is
            -- program at $C000 (OS offset 0)
            when 0      => return x"A2";  -- LDX #$00
            when 1      => return x"00";
            when 2      => return x"8E";  -- STX $D01A
            when 3      => return x"1A";
            when 4      => return x"D0";
            when 5      => return x"E8";  -- INX
            when 6      => return x"4C";  -- JMP $C002
            when 7      => return x"02";
            when 8      => return x"C0";
            -- (IRQ/NMI handler at $C010, see IRQ_HANDLER)
            -- reset entry at $C020: AUDC1 = $1F on $D211, then the loop
            -- (or the TEST_PROG program at $C100 / $C300)
            when 32     => return x"A9";  -- LDA #$1F
            when 33     => return x"1F";
            when 34     => return x"8D";  -- STA $D211
            when 35     => return x"11";
            when 36     => return x"D2";
            when 37     => return x"4C";  -- JMP $C000 / $C100 / $C300
            when 38     => return x"00";
            when 39     => return entry_hi;
            -- vectors
            when 16378  => return x"10";  -- $FFFA NMI lo
            when 16379  => return x"C0";  -- $FFFB NMI hi
            when 16380  => return x"20";  -- $FFFC RESET lo
            when 16381  => return x"C0";  -- $FFFD RESET hi
            when 16382  => return x"10";  -- $FFFE IRQ lo
            when 16383  => return x"C0";  -- $FFFF IRQ hi
            when others => return x"EA";  -- NOP filler
        end case;
    end function;

begin
    pal_in    <= '1' when PAL_MODE = 1 else '0';
    stereo_in <= '1' when STEREO_MODE = 1 else '0';
    ram_size_in <= std_logic_vector(to_unsigned(RAM_SIZE, 3));

    coreclk : process
    begin
        while not done loop
            clk_core <= '1'; wait for TCLK/2;
            clk_core <= '0'; wait for TCLK/2;
        end loop;
        wait;
    end process;

    -- clk_vid = clk_core/4, edge-aligned (same PLL on hardware)
    vidclk : process
    begin
        while not done loop
            clk_vid <= '1'; wait for 2*TCLK;
            clk_vid <= '0'; wait for 2*TCLK;
        end loop;
        wait;
    end process;

    dut : entity work.atari800_pocket
    generic map ( V_PIC_TOP => 20, PROMPT_QUIET_BITS => 12 )
    port map (
        clk_core => clk_core,
        clk_vid  => clk_vid,
        reset_n  => reset_n,

        loader_en     => loader_en,
        loader_region => loader_region,
        loader_addr   => loader_addr,
        loader_data   => loader_data,

        video_r  => video_r,
        video_g  => video_g,
        video_b  => video_b,
        video_de => video_de,
        video_hs => video_hs,
        video_vs => video_vs,

        audio_l => audio_l,
        audio_r => audio_r,

        joy1_n        => tb_joy1_n,
        joy2_n        => "11111",
        consol_start  => '0',
        consol_select => '0',
        consol_option => '0',
        key_return    => tb_key_return,
        key_space     => '0',
        cart_detach   => '0',
        disk_detach   => '0',
        boot_basic    => '0',   -- ship default (suppressed automatically when
                                -- a disk is mounted with no cartridge)

        disk_ld_en    => disk_ld_en,
        disk_ld_addr  => disk_ld_addr,
        disk_ld_data  => disk_ld_data,
        cart_ld_en    => '0',
        cart_ld_addr  => (others => '0'),
        cart_ld_data  => (others => '0'),
        h_pos         => x"08",
        stereo        => stereo_in,
        pal           => pal_in,
        ram_size      => ram_size_in,
        disk_size     => disk_size,
        disk_size_tog => disk_size_tog,
        st_req        => st_req,
        st_we         => st_we,
        st_addr       => st_addr,
        st_wdata      => st_wdata,
        st_be         => st_be,
        st_rdata      => st_rdata,
        st_ack        => st_ack,
        xr_req        => xr_req,
        xr_we         => xr_we,
        xr_addr       => xr_addr,
        xr_wdata      => xr_wdata,
        xr_be         => xr_be,
        xr_rdata      => xr_rdata,
        xr_ack        => xr_ack,
        disk_act      => disk_act,
        load_ask      => load_ask,
        reset_req     => reset_req,

        dbg_sio_cmd_ready => dbg_sio_cmd_ready,
        dbg_sio_cmd_bytes => dbg_sio_cmd_bytes,
        dbg_sio_tx_pulse  => dbg_sio_tx_pulse,
        dbg_sio_tx_data   => dbg_sio_tx_data,
        dbg_sio_mounted   => dbg_sio_mounted,
        dbg_sio_lines     => dbg_sio_lines,

        dbg_sof       => dbg_sof,
        dbg_blank     => dbg_blank,
        dbg_mem_done  => dbg_mem_done,
        dbg_mem_addr  => dbg_mem_addr,
        dbg_mem_write => dbg_mem_write,
        dbg_mem_rdata => dbg_mem_rdata,
        dbg_mem_wdata => dbg_mem_wdata,
        dbg_prompt    => dbg_prompt
    );

    -- reset prompt test (TEST_PROG 4); the times put the box across the
    -- frame1.ppm dump of a 3-frame run
    reqcount : process(clk_core)
    begin
        if rising_edge(clk_core) then
            if reset_req = '1' then
                reset_req_count <= reset_req_count + 1;
            end if;
        end if;
    end process;

    prompttest : process
        variable t0 : time;
    begin
        if TEST_PROG /= 4 then
            wait;
        end if;
        wait until reset_n = '1';
        wait for 2 ms;
        -- 1. load from the menu with A still held from confirming the file
        tb_joy1_n(4) <= '0';
        load_ask <= '1'; wait for 1 us; load_ask <= '0';
        t0 := now;
        wait until dbg_prompt = '1' for 5 ms;
        assert dbg_prompt = '1' report "CHECK FAILED: reset prompt did not appear" severity error;
        report "RESET PROMPT: shown " & integer'image((now - t0) / 1 us) & " us after the load request";
        wait for 1 ms;
        assert reset_req_count = 0
            report "CHECK FAILED: A held over from the menu answered the prompt" severity error;
        assert dbg_prompt = '1' report "CHECK FAILED: prompt closed by a held button" severity error;
        tb_joy1_n(4) <= '1';
        -- 2. leave it up across frame 1, then answer A
        wait for 50 ms;
        assert dbg_prompt = '1' report "CHECK FAILED: prompt closed on its own" severity error;
        tb_joy1_n(4) <= '0'; wait for 200 us; tb_joy1_n(4) <= '1';
        wait for 100 us;
        assert reset_req_count = 1
            report "CHECK FAILED: A did not request a reset (count " &
                   integer'image(reset_req_count) & ")" severity error;
        assert dbg_prompt = '0' report "CHECK FAILED: prompt still up after A" severity error;
        -- 3. another load, answered B: no reset
        load_ask <= '1'; wait for 1 us; load_ask <= '0';
        wait until dbg_prompt = '1' for 5 ms;
        assert dbg_prompt = '1' report "CHECK FAILED: prompt did not appear again" severity error;
        wait for 200 us;
        tb_key_return <= '1'; wait for 200 us; tb_key_return <= '0';
        wait for 100 us;
        assert dbg_prompt = '0' report "CHECK FAILED: prompt still up after B" severity error;
        assert reset_req_count = 1
            report "CHECK FAILED: B requested a reset" severity error;
        report "RESET PROMPT: done, reset requests = " & integer'image(reset_req_count) &
               " (want 1)";
        wait;
    end process;

    -- memory transaction trace -> mem_trace.log (full boot, capped)
    memtrace : process
        variable n : integer := 0;
        variable l : line;
        file tf : text;
    begin
        wait until reset_n = '1';
        file_open(tf, "mem_trace.log", write_mode);
        while not done and n < 5000000 loop
            wait until rising_edge(clk_core);
            if dbg_mem_done = '1' then
                if dbg_mem_write = '1' then
                    write(l, "WR " & hex(dbg_mem_addr) & " " & hex(dbg_mem_wdata));
                else
                    write(l, "RD " & hex(dbg_mem_addr) & " " & hex(dbg_mem_rdata));
                end if;
                writeline(tf, l);
                n := n + 1;
            end if;
        end loop;
        file_close(tf);
        report "=== memtrace done (" & integer'image(n) & " transactions) ===";
        wait;
    end process;

    -- behavioral second PSRAM (extended RAM): word-addressed up to the
    -- 1088K mode's top (0x87FFF), XRAM_LAT cycles from request to ack, byte
    -- enables honoured. Powers up to $A5A5 so a bank that was never written
    -- cannot pass the read-back by accident.
    xstorage : process(clk_core)
        type xmem_t is array (0 to 16#87FFF#) of std_logic_vector(15 downto 0);
        variable mem : xmem_t := (others => x"A5A5");
        variable lat : integer := 0;
        variable w : std_logic_vector(15 downto 0);
        variable a : integer;
    begin
        if rising_edge(clk_core) then
            xr_ack <= '0';
            if xr_req = '1' and xr_ack = '0' then
                if lat < XRAM_LAT - 1 then
                    lat := lat + 1;
                else
                    lat := 0;
                    a := to_integer(unsigned(xr_addr));
                    assert a >= 16#10000# and a <= 16#87FFF#
                        report "CHECK FAILED: extended RAM word address out of range: " & hex(xr_addr)
                        severity error;
                    if a > 16#87FFF# then a := 0; end if;
                    if xr_we = '1' then
                        w := mem(a);
                        if xr_be(0) = '1' then w(7 downto 0)  := xr_wdata(7 downto 0);  end if;
                        if xr_be(1) = '1' then w(15 downto 8) := xr_wdata(15 downto 8); end if;
                        mem(a) := w;
                    else
                        xr_rdata <= mem(a);
                    end if;
                    xr_ack <= '1';
                    xr_count <= xr_count + 1;
                end if;
            end if;
        end if;
    end process;

    -- test-program results: bytes written to $0600-$061F
    resmon : process
        variable res : byte_arr(0 to 31) := (others => x"FF");
        variable idx : integer;
        variable expect : std_logic_vector(7 downto 0);
        variable t_start, t_done : time := 0 ns;
        variable cmds : string(1 to 16) := (others => ' ');
        variable ncmd : integer := 0;
        variable cpu_cycles, kbps : integer;
    begin
        wait until reset_n = '1';
        loop
            wait until rising_edge(clk_core) or done;
            exit when done;
            if dbg_mem_done = '1' and dbg_mem_write = '1' and
               dbg_mem_addr(24 downto 5) = x"00030" then
                idx := to_integer(unsigned(dbg_mem_addr(4 downto 0)));
                res(idx) := dbg_mem_wdata;
            end if;
            -- fast XEX port commands ($07FF)
            if dbg_mem_done = '1' and dbg_mem_write = '1' and
               unsigned(dbg_mem_addr) = to_unsigned(XEX_FAST_CMD_ADDR, 25) then
                -- (the loader copy itself writes the image's $00 there)
                if ncmd < 8 and dbg_mem_wdata /= x"00" then
                    cmds(2*ncmd + 1 to 2*ncmd + 2) := hex(dbg_mem_wdata);
                    ncmd := ncmd + 1;
                end if;
                if unsigned(dbg_mem_wdata) = to_unsigned(XEX_FAST_START, 8) then
                    t_start := now;
                elsif unsigned(dbg_mem_wdata) = to_unsigned(XEX_FAST_DONE, 8) then
                    t_done := now;
                end if;
            end if;
        end loop;
        if TEST_PROG = 1 then
            report "RAM TEST (RAM_SIZE=" & integer'image(RAM_SIZE) & ", " &
                   integer'image(bank_count) & " banks): result $" & hex(res(0)) &
                   ", extended-RAM PSRAM accesses = " & integer'image(xr_count);
            assert res(0) = x"AA"
                report "CHECK FAILED: RAM bank test, result $" & hex(res(0)) &
                       ", failing bank index $" & hex(res(1))
                severity error;
            if RAM_SIZE >= 2 then
                assert xr_count > 0
                    report "CHECK FAILED: no access reached the extended-RAM PSRAM"
                    severity error;
            else
                assert xr_count = 0
                    report "CHECK FAILED: 64K/128K mode touched the extended-RAM PSRAM"
                    severity error;
            end if;
        elsif TEST_PROG = 2 then
            if STEREO_MODE = 1 then expect := x"01"; else expect := x"00"; end if;
            report "STEREO DETECT (STEREO=" & integer'image(STEREO_MODE) & "): " &
                   "RANDOM/SKCTL=" & hex(res(16)) & " IRQST=" & hex(res(17)) &
                   " CPU-IRQ=" & hex(res(18)) & " CHAONG=" & hex(res(20)) &
                   " (RANDOM1 AND=$" & hex(res(21)) & ")" &
                   " SKSTAT@D21F=$" & hex(res(19)) & ", done=$" & hex(res(0));
            assert res(0) = x"AA" report "CHECK FAILED: detection program did not finish" severity error;
            assert res(16) = expect report "CHECK FAILED: RANDOM/SKCTL method" severity error;
            assert res(17) = expect report "CHECK FAILED: IRQST method" severity error;
            assert res(18) = expect report "CHECK FAILED: CPU IRQ method" severity error;
            assert res(20) = expect report "CHECK FAILED: CHAONG method (SKCTL1 init, RANDOM1)" severity error;
        elsif TEST_PROG = 3 then
            report "FAST XEX LOAD: result $" & hex(res(0)) & ", init $" & hex(res(1)) &
                   ", data sum $" & hex(res(2)) & ", port read during init $" & hex(res(3)) &
                   ", port commands: " & cmds(1 to 2*ncmd);
            if t_done > t_start and t_start > 0 ns then
                -- CPU clock = clk_core / 16
                cpu_cycles := (t_done - t_start) / (16 * TCLK);
                kbps := to_integer(unsigned(disk_size)) * 1000 / ((t_done - t_start) / 1 us);
                report "FAST XEX LOAD: " & integer'image(to_integer(unsigned(disk_size))) &
                       " bytes in " & integer'image(cpu_cycles) & " CPU cycles (" &
                       integer'image(cpu_cycles / to_integer(unsigned(disk_size))) &
                       " per byte, ~" & integer'image(kbps) & " KB/s without ANTIC DMA)";
            end if;
            assert res(0) = x"AA"
                report "CHECK FAILED: loaded program reported $" & hex(res(0)) &
                       " (want $AA; $FF = it never ran)" severity error;
            assert res(1) = x"11" report "CHECK FAILED: INITAD segment was not called" severity error;
            assert res(3) = x"00" report "CHECK FAILED: fast port not paused during INITAD" severity error;
            assert cmds(1 to 8) = "5AC33CA5"
                report "CHECK FAILED: port command sequence " & cmds(1 to 2*ncmd) &
                       " (want 5A C3 3C A5)" severity error;
        end if;
        wait;
    end process;

    -- behavioral PSRAM: 512 KB, 3-cycle latency, honours byte enables
    storage : process(clk_core)
        type stmem_t is array (0 to 262143) of std_logic_vector(15 downto 0);
        variable mem : stmem_t;
        variable lat : integer := 0;
        variable w : std_logic_vector(15 downto 0);
    begin
        if rising_edge(clk_core) then
            st_ack <= '0';
            if st_req = '1' and st_ack = '0' then
                if lat < 3 then
                    lat := lat + 1;
                else
                    lat := 0;
                    if st_we = '1' then
                        w := mem(to_integer(unsigned(st_addr(17 downto 0))));
                        if st_be(0) = '1' then w(7 downto 0)  := st_wdata(7 downto 0);  end if;
                        if st_be(1) = '1' then w(15 downto 8) := st_wdata(15 downto 8); end if;
                        mem(to_integer(unsigned(st_addr(17 downto 0)))) := w;
                    else
                        st_rdata <= mem(to_integer(unsigned(st_addr(17 downto 0))));
                    end if;
                    st_ack <= '1';
                end if;
            end if;
        end if;
    end process;

    -- stream the disk image into the loader port (like the APF would)
    diskload : process
        type char_file is file of character;
        file f : char_file;
        variable c0, c1 : character;
        variable widx : integer := 0;
        variable nbytes : integer := 0;
        variable w : std_logic_vector(15 downto 0);
    begin
        if DISK_FILE'length = 0 then
            disk_loaded <= true;
            wait;
        end if;
        wait for 40*TCLK;
        file_open(f, DISK_FILE, read_mode);
        while not endfile(f) loop
            read(f, c0);
            nbytes := nbytes + 1;
            w(7 downto 0) := std_logic_vector(to_unsigned(character'pos(c0), 8));
            if not endfile(f) then
                read(f, c1);
                nbytes := nbytes + 1;
                w(15 downto 8) := std_logic_vector(to_unsigned(character'pos(c1), 8));
            else
                w(15 downto 8) := (others => '0');
            end if;
            wait until rising_edge(clk_core);
            disk_ld_en   <= '1';
            disk_ld_addr <= std_logic_vector(to_unsigned(widx, 23));
            disk_ld_data <= w;
            wait until rising_edge(clk_core);
            disk_ld_en <= '0';
            for k in 0 to 16 loop
                wait until rising_edge(clk_core);
            end loop;
            widx := widx + 1;
        end loop;
        file_close(f);
        -- publish the exact size (as core_top does from the datatable)
        disk_size <= std_logic_vector(to_unsigned(nbytes, 24));
        wait until rising_edge(clk_core);
        disk_size_tog <= not disk_size_tog;
        report "disk image streamed: " & integer'image(nbytes) & " bytes";
        disk_loaded <= true;
        wait;
    end process;

    -- SIO exchange monitor: command frames + every response byte
    siomon : process
        variable n_cmd, n_tx : integer := 0;
        variable ready_d : std_logic := '0';
    begin
        wait until reset_n = '1';
        report "SIO: mounted flags (mnt/xfd/xex/atr) = " &
               integer'image(to_integer(unsigned(dbg_sio_mounted)));
        while not done loop
            wait until rising_edge(clk_core);
            if dbg_sio_cmd_ready = '1' and ready_d = '0' and n_cmd < 40 then
                n_cmd := n_cmd + 1;
                report "SIO CMD: dev=" & hex(dbg_sio_cmd_bytes(7 downto 0)) &
                       " cmd=" & hex(dbg_sio_cmd_bytes(15 downto 8)) &
                       " aux=" & hex(dbg_sio_cmd_bytes(31 downto 16)) &
                       " ck="  & hex(dbg_sio_cmd_bytes(39 downto 32));
            end if;
            ready_d := dbg_sio_cmd_ready;
            if dbg_sio_tx_pulse = '1' and n_tx < 40 then
                n_tx := n_tx + 1;
                report "SIO TX: " & hex(dbg_sio_tx_data);
            end if;
        end loop;
        report "SIO totals: " & integer'image(n_cmd) & " cmds, " &
               integer'image(n_tx) & " tx bytes";
        wait;
    end process;

    -- pin-level monitor: command-line edges, TXD edges, 1.79 MHz tick liveness
    pinmon : process
        variable cmd_d, txd_d, rxd_d : std_logic := '1';
        variable n_cmd_edge, n_txd_edge, n_rxd_edge : integer := 0;
        variable e179_ticks : integer := 0;
        variable cyc : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            cyc := cyc + 1;
            if dbg_sio_lines(0) = '1' then
                e179_ticks := e179_ticks + 1;
            end if;
            if cyc = 2000000 then   -- ~70 ms in
                report "PIN: e179 ticks in first 2M cycles = " & integer'image(e179_ticks);
            end if;
            if dbg_sio_lines(1) /= rxd_d then
                n_rxd_edge := n_rxd_edge + 1;
                if n_rxd_edge <= 6 or (n_rxd_edge mod 100) = 0 then
                    report "PIN: RXD edge #" & integer'image(n_rxd_edge) &
                           " at cycle " & integer'image(cyc);
                end if;
            end if;
            rxd_d := dbg_sio_lines(1);
            if dbg_sio_lines(3) /= cmd_d and n_cmd_edge < 20 then
                n_cmd_edge := n_cmd_edge + 1;
                report "PIN: SIO_COMMAND -> " & std_logic'image(dbg_sio_lines(3)) &
                       " at cycle " & integer'image(cyc);
            end if;
            cmd_d := dbg_sio_lines(3);
            if dbg_sio_lines(2) /= txd_d then
                n_txd_edge := n_txd_edge + 1;
                if n_txd_edge <= 10 then
                    report "PIN: SIO_TXD edge #" & integer'image(n_txd_edge) &
                           " at cycle " & integer'image(cyc);
                end if;
            end if;
            txd_d := dbg_sio_lines(2);
        end loop;
        report "PIN totals: cmd edges=" & integer'image(n_cmd_edge) &
               " txd edges=" & integer'image(n_txd_edge) &
               " e179=" & integer'image(e179_ticks);
        wait;
    end process;

    -- disk activity monitor: counts served READ/WRITE commands
    actmon : process
        variable n : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            if disk_act = '1' then
                n := n + 1;
                if n <= 20 or (n mod 50) = 0 then
                    report "disk server: command #" & integer'image(n);
                end if;
                wait until disk_act = '0' or done;
            end if;
        end loop;
        report "disk server served " & integer'image(n) & " READ/WRITE commands";
        wait;
    end process;

    stim : process
    begin
        reset_n <= '0';
        wait for 20*TCLK;

        if EMBEDDED_BOOT = 1 then
            wait until disk_loaded;
            wait for 200*TCLK;
            report "=== releasing reset (embedded AltirraOS boot) ===";
            reset_n <= '1';
            wait until done;
            report "=== stimulus done ===";
            wait;
        end if;

        -- stream OS ROM (region 00), one byte every 4 clk_core like data_loader
        for i in 0 to 16383 loop
            wait until rising_edge(clk_core);
            loader_en     <= '1';
            loader_region <= "00";
            loader_addr   <= std_logic_vector(to_unsigned(i, 17));
            loader_data   <= os_byte(i);
            wait until rising_edge(clk_core);
            loader_en     <= '0';
            wait until rising_edge(clk_core);
            wait until rising_edge(clk_core);
        end loop;

        -- stream dummy BASIC (region 01), NOPs
        for i in 0 to 8191 loop
            wait until rising_edge(clk_core);
            loader_en     <= '1';
            loader_region <= "01";
            loader_addr   <= std_logic_vector(to_unsigned(i, 17));
            loader_data   <= x"EA";
            wait until rising_edge(clk_core);
            loader_en     <= '0';
            wait until rising_edge(clk_core);
            wait until rising_edge(clk_core);
        end loop;

        wait for 100*TCLK;
        if TEST_PROG = 3 and not disk_loaded then
            wait until disk_loaded;   -- the .xex must be mounted before boot
            wait for 100*TCLK;
        end if;
        report "=== releasing reset ===";
        reset_n <= '1';

        wait until done;
        report "=== stimulus done ===";
        wait;
    end process;

    -- capture-side alignment probe: count Atari lines from SOF to first DE
    probe : process
        variable clks_since_sof : integer := 0;
        variable reported : integer := 0;
    begin
        wait until reset_n = '1';
        while not done loop
            wait until rising_edge(clk_core);
            clks_since_sof := clks_since_sof + 1;
            if dbg_sof = '1' then
                clks_since_sof := 0;
            end if;
            if dbg_blank = '0' and clks_since_sof > 100 and reported < 3 then
                cap_first_line <= clks_since_sof / 1824;
                report "first active pixel at line " &
                    integer'image(clks_since_sof / 1824) &
                    " (+" & integer'image(clks_since_sof mod 1824) & " clks) after SOF";
                reported := reported + 1;
                -- wait for next field before reporting again
                wait until dbg_sof = '1' or done;
                clks_since_sof := 0;
            end if;
        end loop;
        wait;
    end process;

    -- output raster checker + PPM dumps
    check : process
        variable vs_last   : integer := -1;
        variable clk_count : integer := 0;
        variable de_in_line : integer := 0;
        variable de_lines   : integer := 0;
        variable frame_no   : integer := 0;
        variable l : line;
        file ppm : text;
        variable ppm_open : boolean := false;
        variable frame_sum : integer := 0;
        variable prev_sum  : integer := -1;
        variable out_first_line : integer := -1;
        variable margin : integer;
    begin
        wait until reset_n = '1';
        loop
            wait until rising_edge(clk_vid);
            clk_count := clk_count + 1;

            if video_de = '1' then
                if out_first_line < 0 and vs_last >= 0 then
                    out_first_line := (clk_count - vs_last) / 456;
                end if;
                de_in_line := de_in_line + 1;
                if ppm_open then
                    write(l, integer'image(to_integer(unsigned(video_r))) & " " &
                             integer'image(to_integer(unsigned(video_g))) & " " &
                             integer'image(to_integer(unsigned(video_b))) & " ");
                    writeline(ppm, l);
                end if;
                frame_sum := frame_sum + to_integer(unsigned(video_r))
                                       + to_integer(unsigned(video_g))
                                       + to_integer(unsigned(video_b));
            end if;
            if video_hs = '1' then
                if de_in_line /= 0 then
                    assert de_in_line = 352
                        report "DE pixels per line = " & integer'image(de_in_line) & " (want 352)"
                        severity warning;
                    de_lines := de_lines + 1;
                end if;
                de_in_line := 0;
            end if;

            if video_vs = '1' then
                if vs_last >= 0 then
                    margin := out_first_line - cap_first_line;
                    report "frame " & integer'image(frame_no) &
                        ": VS-to-VS = " & integer'image(clk_count - vs_last) &
                        " clks (want " & integer'image(VS_PERIOD) & " = 456*" &
                        integer'image(lines_per_field) & "), DE lines = " &
                        integer'image(de_lines) &
                        ", first DE line = " & integer'image(out_first_line) &
                        " (capture " & integer'image(cap_first_line) &
                        ", margin " & integer'image(margin) & ")" &
                        ", frame pixel sum = " & integer'image(frame_sum);
                    if frame_no >= 1 then
                        assert clk_count - vs_last = VS_PERIOD
                            report "CHECK FAILED: VS-to-VS is not 456 x lines per field"
                            severity error;
                        assert de_lines = 240
                            report "CHECK FAILED: DE lines per frame /= 240"
                            severity error;
                        assert margin >= 1 and margin <= 7
                            report "CHECK FAILED: readout/capture margin outside 1..7 lines"
                            severity error;
                        assert frame_sum > 0
                            report "frame is all black!" severity error;
                        assert frame_sum /= prev_sum
                            report "frame identical to previous (colour not cycling?)"
                            severity warning;
                    end if;
                    prev_sum := frame_sum;
                    if ppm_open then
                        file_close(ppm);
                        ppm_open := false;
                        report "wrote frame" & integer'image(frame_no) & ".ppm";
                    end if;
                    frame_no := frame_no + 1;
                    if frame_no >= RUN_FRAMES then
                        done <= true;
                        wait;
                    end if;
                    -- dump only the last two frames (PPM writes are slow)
                    if frame_no >= RUN_FRAMES-2 and not ppm_open then
                        file_open(ppm, "frame" & integer'image(frame_no) & ".ppm", write_mode);
                        write(l, string'("P3")); writeline(ppm, l);
                        write(l, string'("352 240")); writeline(ppm, l);
                        write(l, string'("255")); writeline(ppm, l);
                        ppm_open := true;
                    end if;
                end if;
                vs_last := clk_count;
                de_lines := 0;
                frame_sum := 0;
                out_first_line := -1;
            end if;
        end loop;
    end process;

    -- audio: compare L/R once the stereo prologue has run (after frame 1)
    audio_check : process
        variable n, n_diff, n_x : integer := 0;
        variable l_min, r_min : integer := 65535;
        variable l_max, r_max : integer := -65536;
        variable lv, rv : integer;
    begin
        wait until reset_n = '1';
        wait for 20 ms;   -- > 1 field; the prologue runs right after reset
        while not done loop
            wait until rising_edge(clk_core) or done;
            exit when done;
            if Is_X(audio_l) or Is_X(audio_r) then n_x := n_x + 1; end if;
            lv := to_integer(signed(audio_l));
            rv := to_integer(signed(audio_r));
            if lv < l_min then l_min := lv; end if;
            if lv > l_max then l_max := lv; end if;
            if rv < r_min then r_min := rv; end if;
            if rv > r_max then r_max := rv; end if;
            if lv /= rv then n_diff := n_diff + 1; end if;
            n := n + 1;
        end loop;
        report "audio: L " & integer'image(l_min) & ".." & integer'image(l_max) &
               ", R " & integer'image(r_min) & ".." & integer'image(r_max) &
               ", samples with L/=R: " & integer'image(n_diff) & " of " &
               integer'image(n) & ", undefined (X/U): " & integer'image(n_x);
        if n > 0 and EMBEDDED_BOOT = 0 then
            if STEREO_MODE = 1 then
                assert n_diff > 0
                    report "CHECK FAILED: stereo on but L = R" severity error;
            else
                assert n_diff = 0
                    report "CHECK FAILED: stereo off but L /= R" severity error;
            end if;
        end if;
        wait;
    end process;

end sim;
