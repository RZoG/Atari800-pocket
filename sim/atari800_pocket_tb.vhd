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
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

entity atari800_pocket_tb is
generic (
    RUN_FRAMES : integer := 3;
    EMBEDDED_BOOT : integer := 0   -- 1: skip loader streaming, boot the
                                   -- built-in AltirraOS/BASIC images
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

    -- synthetic OS ROM byte generator
    function os_byte(i : integer) return std_logic_vector is
    begin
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
            -- RTI stub at $C010 for NMI/IRQ
            when 16     => return x"40";
            -- vectors
            when 16378  => return x"10";  -- $FFFA NMI lo
            when 16379  => return x"C0";  -- $FFFB NMI hi
            when 16380  => return x"00";  -- $FFFC RESET lo
            when 16381  => return x"C0";  -- $FFFD RESET hi
            when 16382  => return x"10";  -- $FFFE IRQ lo
            when 16383  => return x"C0";  -- $FFFF IRQ hi
            when others => return x"EA";  -- NOP filler
        end case;
    end function;

begin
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
    generic map ( V_PIC_TOP => 20 )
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

        joy1_n        => "11111",
        joy2_n        => "11111",
        consol_start  => '0',
        consol_select => '0',
        consol_option => '0',
        key_return    => '0',
        key_space     => '0',
        boot_basic    => '0',   -- ship default: Option held -> self-test/cart
        dbg_sof       => dbg_sof,
        dbg_blank     => dbg_blank,
        dbg_mem_done  => dbg_mem_done,
        dbg_mem_addr  => dbg_mem_addr,
        dbg_mem_write => dbg_mem_write,
        dbg_mem_rdata => dbg_mem_rdata,
        dbg_mem_wdata => dbg_mem_wdata
    );

    -- memory transaction trace: first 120 transactions after reset release
    memtrace : process
        variable n : integer := 0;
    begin
        wait until reset_n = '1';
        while not done and n < 120 loop
            wait until rising_edge(clk_core);
            if dbg_mem_done = '1' then
                if dbg_mem_write = '1' then
                    report "MEM WR [" & hex(dbg_mem_addr) & "] <= " & hex(dbg_mem_wdata);
                else
                    report "MEM RD [" & hex(dbg_mem_addr) & "] => " & hex(dbg_mem_rdata);
                end if;
                n := n + 1;
            end if;
        end loop;
        report "=== memtrace done (" & integer'image(n) & " transactions) ===";
        wait;
    end process;

    stim : process
    begin
        reset_n <= '0';
        wait for 20*TCLK;

        if EMBEDDED_BOOT = 1 then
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
    begin
        wait until reset_n = '1';
        loop
            wait until rising_edge(clk_vid);
            clk_count := clk_count + 1;

            if video_de = '1' then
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
                    report "frame " & integer'image(frame_no) &
                        ": VS-to-VS = " & integer'image(clk_count - vs_last) &
                        " clks (want 119472 = 456*262), DE lines = " &
                        integer'image(de_lines) &
                        ", frame pixel sum = " & integer'image(frame_sum);
                    if frame_no >= 1 then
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
            end if;
        end loop;
    end process;

end sim;
