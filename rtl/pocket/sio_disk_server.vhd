---------------------------------------------------------------------------
-- sio_disk_server -- hardware replacement for the Tang Nano PicoRV32 SIO
-- firmware (sio_process_command / mount_atr / mount_xex / xex_read_sector).
--
-- The whole disk image is streamed into external storage (PSRAM) by the APF
-- data loader at file-pick time (ld_* port); this FSM answers Atari SIO
-- D1: commands through the real sio_handler serial path, exactly like the
-- proven firmware did:
--   STATUS $53 : 'A' , 'C' , 4-byte status block + checksum
--   READ   $52 : 'A' , 'C' , 128/256 data bytes + checksum   (from storage)
--   WRITE  $50/$57 : 'A' , receive frame , 'A' , 'C'         (to storage)
--   other  : 'N'
-- with the firmware's inter-frame gaps (250 us), TX-drain waits (20 ms cap
-- + 600 us) and command-line turnaround (4 ms cap).
--
-- Image format is detected from the loaded CONTENT (no filenames on APF):
--   bytes 0,1 = $96,$02      -> .atr  (sector size from bytes 4,5; data at +16)
--   bytes 0,1 = $FF,$FF      -> .xex  (served as virtual boot disk: baked
--                               512-byte 6502 loader as sectors 1..4, file
--                               bytes from sector 5; 24-bit length patched
--                               live at the three XEX_REM*_OFF positions)
--   else, size multiple of 128 -> .xfd (raw; 256-byte sectors iff 183936)
--
-- Writes go to storage only (in-session persistence; lost at core exit).
-- Timing follows firmware.c v2.3.1; sio_handler TX is a 1-byte holding
-- register, so bytes are paced individually (poll full flag) as before.
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.xex_loader_pkg.all;

entity sio_disk_server is
generic (
    CLK_HZ : integer := 28687500
);
port (
    clk     : in std_logic;
    reset_n : in std_logic;   -- PLL-lock level reset (not the Atari reset)

    -- Atari core SIO pins (same clock domain) + the 1.79 MHz tick
    pokey_enable : in  std_logic;   -- ENABLE_179_EARLY from the core
    sio_command  : in  std_logic;   -- core SIO_COMMAND output
    sio_txd      : in  std_logic;   -- core SIO_TXD output (Atari transmits)
    sio_clock    : in  std_logic;   -- core SIO_CLOCK output
    sio_rxd      : out std_logic;   -- to core SIO_RXD (we transmit)

    -- disk image load stream (16-bit words, in-order, from data_loader)
    ld_en    : in std_logic;
    ld_addr  : in std_logic_vector(22 downto 0);  -- 16-bit word address
    ld_data  : in std_logic_vector(15 downto 0);  -- [7:0]=even byte, [15:8]=odd

    -- exact file size from the APF datatable (quasi-static; latch on toggle)
    size_exact : in std_logic_vector(23 downto 0);
    size_tog   : in std_logic;

    -- storage port (PSRAM behind an ack handshake; 16-bit words).
    -- st_req is held high until the 1-cycle st_ack (read data valid then).
    st_req   : out std_logic;
    st_we    : out std_logic;
    st_addr  : out std_logic_vector(21 downto 0);  -- 16-bit word address
    st_wdata : out std_logic_vector(15 downto 0);
    st_be    : out std_logic_vector(1 downto 0);
    st_rdata : in  std_logic_vector(15 downto 0);
    st_ack   : in  std_logic;

    -- activity (for a future on-screen indicator)
    disk_act : out std_logic;

    -- simulation debug taps
    dbg_cmd_ready : out std_logic;
    dbg_cmd_bytes : out std_logic_vector(39 downto 0);
    dbg_tx_pulse  : out std_logic;
    dbg_tx_data   : out std_logic_vector(7 downto 0);
    dbg_mounted   : out std_logic_vector(3 downto 0)
);
end sio_disk_server;

architecture rtl of sio_disk_server is

    constant US250  : integer := (CLK_HZ / 1000000 + 1) * 250;
    constant US600  : integer := (CLK_HZ / 1000000 + 1) * 600;
    constant MS4    : integer := (CLK_HZ / 1000) * 4;
    constant MS20   : integer := (CLK_HZ / 1000) * 20;
    constant MS100  : integer := (CLK_HZ / 1000) * 100;

    -- sio_handler register interface
    signal h_addr  : std_logic_vector(4 downto 0) := (others => '0');
    signal h_wdata : std_logic_vector(7 downto 0) := (others => '0');
    signal h_en    : std_logic := '0';
    signal h_wr    : std_logic := '0';
    signal h_rdata : std_logic_vector(15 downto 0);

    -- command-frame capture ports
    signal cmd_bytes  : std_logic_vector(39 downto 0);
    signal cmd_status : std_logic_vector(7 downto 0);
    signal cmd_seq    : std_logic_vector(7 downto 0);
    signal cmd_ack    : std_logic := '0';

    -- latched command frame
    signal f_device, f_cmd, f_aux1, f_aux2, f_cksum : unsigned(7 downto 0) := (others => '0');
    signal last_seq : std_logic_vector(7 downto 0) := (others => '0');

    -- mount state, derived from the load stream + exact size
    signal hdr_b0, hdr_b1, hdr_b4, hdr_b5 : std_logic_vector(7 downto 0) := (others => '0');
    signal ld_seen      : std_logic := '0';
    signal size_counted : unsigned(23 downto 0) := (others => '0');
    signal size_lat     : unsigned(23 downto 0) := (others => '0');
    signal size_tog_d   : std_logic := '0';
    signal file_size    : unsigned(23 downto 0);
    signal is_atr, is_xex, is_xfd, mounted : std_logic;
    signal sec_size_256 : std_logic;
    signal hdr_off      : unsigned(4 downto 0);   -- 16 or 0

    -- loader write queue (4 deep) into storage
    type ldq_t is array (0 to 3) of std_logic_vector(38 downto 0);
    signal ldq : ldq_t := (others => (others => '0'));
    signal ldq_wp, ldq_rp : unsigned(1 downto 0) := (others => '0');
    signal ldq_cnt : unsigned(2 downto 0) := (others => '0');

    -- storage arbitration
    type owner_t is (OWN_NONE, OWN_LD, OWN_SRV);
    signal owner : owner_t := OWN_NONE;
    signal srv_ack : std_logic;

    -- sector write buffer (256 bytes, collected before committing)
    type wbuf_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal wbuf : wbuf_t := (others => (others => '0'));

    -- FSM
    type state_t is (
        S_IDLE, S_LATCH, S_CK_LOOP, S_CK_DONE,
        S_CMDH_RD, S_CMDH_CHK,
        S_DISPATCH,
        S_RD2, S_RD3,                   -- generic capture-read (settle+sample)
        S_DELAY,
        S_TXB_POLL, S_TXB_W2, S_TXB_CHK, S_TXB_WR,
        S_WTE_POLL, S_WTE_W2, S_WTE_CHK,
        S_WR_RXW2,
        S_ST_A, S_ST_C, S_ST_GAP, S_ST_LOOP,
        S_RD_A, S_RD_ERR, S_RD_C, S_RD_GAP, S_RD_FETCH, S_RD_WAIT, S_RD_TX, S_RD_CK,
        S_WR_A, S_WR_RXPOLL, S_WR_RXCHK, S_WR_RXPOP, S_WR_RXGOT,
        S_WR_COMMIT, S_WR_CWAIT, S_WR_A2, S_WR_GAP, S_WR_C,
        S_WR_NAK, S_WR_ERR,
        S_NAK_TX, S_E_TX,
        S_DONE
    );
    signal st : state_t := S_IDLE;

    -- micro-op plumbing
    signal ret_st   : state_t := S_IDLE;   -- continuation after DELAY / WTE / RD2
    signal ret2_st  : state_t := S_IDLE;   -- continuation after a TXB byte
    signal op_rd_q  : std_logic_vector(15 downto 0) := (others => '0');
    signal delay_cnt : integer range 0 to 1048575 := 0;
    signal to_cnt    : integer range 0 to 4194303 := 0;
    signal txb_data  : std_logic_vector(7 downto 0) := (others => '0');

    -- transfer bookkeeping
    signal ck_i     : integer range 0 to 4 := 0;
    signal cksum    : unsigned(7 downto 0) := (others => '0');
    signal sector   : unsigned(15 downto 0) := (others => '0');
    signal sec_len  : integer range 0 to 256 := 128;
    signal sec_off  : unsigned(23 downto 0) := (others => '0');
    signal cur_off  : unsigned(23 downto 0) := (others => '0');
    signal idx      : integer range 0 to 257 := 0;
    signal cur_byte : std_logic_vector(7 downto 0) := (others => '0');
    signal rd_valid : std_logic := '0';
    signal stat_b0  : std_logic_vector(7 downto 0);

    -- server-side storage op request
    signal srq, swe : std_logic := '0';
    signal saddr : std_logic_vector(21 downto 0) := (others => '0');
    signal swdata : std_logic_vector(15 downto 0) := (others => '0');
    signal sbe : std_logic_vector(1 downto 0) := "11";

    function add_ck(a : unsigned(7 downto 0); b : unsigned(7 downto 0)) return unsigned is
        variable s : unsigned(8 downto 0);
    begin
        s := ('0' & a) + ('0' & b);
        return s(7 downto 0) + ("0000000" & s(8));   -- end-around carry
    end function;

begin

    dbg_cmd_ready <= cmd_status(0);
    dbg_cmd_bytes <= cmd_bytes;
    dbg_tx_pulse  <= h_en and h_wr when h_addr = "00000" else '0';
    dbg_tx_data   <= h_wdata;
    dbg_mounted   <= mounted & is_xfd & is_xex & is_atr;

    ------------------------------------------------------------------------
    -- mount state from the load stream
    ------------------------------------------------------------------------
    process(clk)
        variable endb : unsigned(23 downto 0);
    begin
        if rising_edge(clk) then
            if ld_en = '1' then
                ld_seen <= '1';
                endb := (unsigned(ld_addr) & '0') + 2;   -- bytes covered so far
                if unsigned(ld_addr) = 0 then
                    hdr_b0 <= ld_data(7 downto 0);
                    hdr_b1 <= ld_data(15 downto 8);
                    size_counted <= to_unsigned(2, 24);
                    size_lat <= (others => '0');   -- new file: forget old exact size
                else
                    if unsigned(ld_addr) = 2 then
                        hdr_b4 <= ld_data(7 downto 0);
                        hdr_b5 <= ld_data(15 downto 8);
                    end if;
                    if endb > size_counted then
                        size_counted <= endb;
                    end if;
                end if;
            end if;
            size_tog_d <= size_tog;
            if size_tog /= size_tog_d then
                size_lat <= unsigned(size_exact);
            end if;
        end if;
    end process;

    file_size <= size_lat when size_lat /= 0 else size_counted;

    is_atr <= '1' when ld_seen = '1' and hdr_b0 = x"96" and hdr_b1 = x"02" and
                       ((hdr_b4 = x"80" and hdr_b5 = x"00") or
                        (hdr_b4 = x"00" and hdr_b5 = x"01"))
                  else '0';
    is_xex <= '1' when ld_seen = '1' and hdr_b0 = x"FF" and hdr_b1 = x"FF" else '0';
    is_xfd <= '1' when ld_seen = '1' and is_atr = '0' and is_xex = '0' and
                       file_size /= 0 and file_size(6 downto 0) = "0000000" else '0';
    mounted <= is_atr or is_xex or is_xfd;

    -- 256-byte sectors: ATR header says 0x0100, or DD-sized raw XFD
    sec_size_256 <= '1' when (is_atr = '1' and hdr_b4 = x"00" and hdr_b5 = x"01") or
                             (is_xfd = '1' and file_size = to_unsigned(183936, 24))
                    else '0';
    hdr_off <= to_unsigned(16, 5) when is_atr = '1' else to_unsigned(0, 5);

    -- STATUS byte 0: 0x10 drive active, |0x20 double density
    stat_b0 <= x"30" when sec_size_256 = '1' else x"10";

    ------------------------------------------------------------------------
    -- storage arbitration with ownership lock: loader queue > server op
    ------------------------------------------------------------------------
    srv_ack <= st_ack when owner = OWN_SRV else '0';

    arb : process(clk)
        variable q : std_logic_vector(38 downto 0);
    begin
        if rising_edge(clk) then
            if ld_en = '1' and ldq_cnt /= 4 then
                ldq(to_integer(ldq_wp)) <= ld_addr & ld_data;   -- 23 + 16 = 39 bits
                ldq_wp <= ldq_wp + 1;
            end if;

            case owner is
            when OWN_NONE =>
                st_req <= '0';
                if ldq_cnt /= 0 then
                    q := ldq(to_integer(ldq_rp));
                    st_req   <= '1';
                    st_we    <= '1';
                    st_addr  <= q(37 downto 16);   -- word address (21:0 of 23)
                    st_wdata <= q(15 downto 0);
                    st_be    <= "11";
                    owner    <= OWN_LD;
                elsif srq = '1' then
                    st_req   <= '1';
                    st_we    <= swe;
                    st_addr  <= saddr;
                    st_wdata <= swdata;
                    st_be    <= sbe;
                    owner    <= OWN_SRV;
                end if;
            when OWN_LD =>
                if st_ack = '1' then
                    st_req <= '0';
                    ldq_rp <= ldq_rp + 1;
                    owner  <= OWN_NONE;
                end if;
            when OWN_SRV =>
                if st_ack = '1' then
                    st_req <= '0';
                    owner  <= OWN_NONE;
                end if;
            end case;

            -- queue count (single process for wp/rp coherence)
            if (ld_en = '1' and ldq_cnt /= 4) and not (owner = OWN_LD and st_ack = '1') then
                ldq_cnt <= ldq_cnt + 1;
            elsif not (ld_en = '1' and ldq_cnt /= 4) and (owner = OWN_LD and st_ack = '1') then
                ldq_cnt <= ldq_cnt - 1;
            end if;
        end if;
    end process;

    ------------------------------------------------------------------------
    -- main FSM
    ------------------------------------------------------------------------
    fsm : process(clk)
        variable v_b   : std_logic_vector(7 downto 0);
        variable v_off : unsigned(23 downto 0);
        variable v_lidx : integer range 0 to XEX_IMG_SIZE-1;
    begin
        if rising_edge(clk) then
            h_en <= '0'; h_wr <= '0'; cmd_ack <= '0';
            disk_act <= '0';
            if srv_ack = '1' then
                srq <= '0';
            end if;

            if reset_n = '0' then
                st <= S_IDLE;
                srq <= '0';
                last_seq <= (others => '0');
            else
                case st is

                when S_IDLE =>
                    if cmd_status(0) = '1' and cmd_seq /= last_seq then
                        last_seq <= cmd_seq;
                        cmd_ack  <= '1';
                        f_device <= unsigned(cmd_bytes(7 downto 0));
                        f_cmd    <= unsigned(cmd_bytes(15 downto 8));
                        f_aux1   <= unsigned(cmd_bytes(23 downto 16));
                        f_aux2   <= unsigned(cmd_bytes(31 downto 24));
                        f_cksum  <= unsigned(cmd_bytes(39 downto 32));
                        st <= S_LATCH;
                    end if;

                when S_LATCH =>
                    cksum  <= (others => '0');
                    ck_i   <= 0;
                    sector <= f_aux2 & f_aux1;
                    st <= S_CK_LOOP;

                when S_CK_LOOP =>
                    case ck_i is
                        when 0 => cksum <= add_ck(cksum, f_device);
                        when 1 => cksum <= add_ck(cksum, f_cmd);
                        when 2 => cksum <= add_ck(cksum, f_aux1);
                        when others => cksum <= add_ck(cksum, f_aux2);
                    end case;
                    if ck_i = 3 then
                        st <= S_CK_DONE;
                    else
                        ck_i <= ck_i + 1;
                    end if;

                when S_CK_DONE =>
                    -- D1: only in v1; anything else is ignored like a missing drive
                    if cksum /= f_cksum or f_device /= x"31" or mounted = '0' then
                        st <= S_IDLE;
                    else
                        to_cnt <= MS4;
                        st <= S_CMDH_RD;
                    end if;

                -- wait for the Atari to release the command line (diag bit 13)
                when S_CMDH_RD =>
                    h_addr <= "00110"; h_en <= '1';
                    ret_st <= S_CMDH_CHK; st <= S_RD2;
                when S_CMDH_CHK =>
                    if op_rd_q(13) = '1' or to_cnt = 0 then
                        st <= S_DISPATCH;
                    else
                        to_cnt <= to_cnt - 1;
                        st <= S_CMDH_RD;
                    end if;

                when S_DISPATCH =>
                    -- sector geometry (128-byte, or 256 with the 3-sector quirk)
                    if sec_size_256 = '0' or is_xex = '1' then
                        sec_len <= 128;
                        v_off := shift_left(resize(sector, 24) - 1, 7) + hdr_off;
                    elsif sector <= 3 then
                        sec_len <= 128;
                        v_off := shift_left(resize(sector, 24) - 1, 7) + hdr_off;
                    else
                        sec_len <= 256;
                        v_off := shift_left(resize(sector, 24) - 4, 8) + 384 + hdr_off;
                    end if;
                    sec_off <= v_off;
                    if sector = 0 then
                        rd_valid <= '0';
                    elsif is_xex = '1' then
                        rd_valid <= '1';
                    elsif v_off + 128 <= file_size then
                        rd_valid <= '1';
                    else
                        rd_valid <= '0';
                    end if;

                    delay_cnt <= US250;
                    st <= S_DELAY;
                    case to_integer(f_cmd) is
                        when 16#53#           => ret_st <= S_ST_A;
                        when 16#52#           => ret_st <= S_RD_A;
                        when 16#50# | 16#57#  => ret_st <= S_WR_A;
                        when others           => ret_st <= S_NAK_TX;
                    end case;

                ----------------------------------------------------------------
                -- micro-ops
                ----------------------------------------------------------------
                when S_RD2 =>                    -- EN visible to handler now
                    st <= S_RD3;
                when S_RD3 =>                    -- data_out_reg fresh: capture
                    op_rd_q <= h_rdata;
                    st <= ret_st;

                when S_DELAY =>
                    if delay_cnt = 0 then
                        st <= ret_st;
                    else
                        delay_cnt <= delay_cnt - 1;
                    end if;

                -- transmit one byte: poll TX-full (reg1 bit9), then write reg0
                when S_TXB_POLL =>
                    h_addr <= "00001"; h_en <= '1';
                    st <= S_TXB_W2;
                when S_TXB_W2 =>
                    st <= S_TXB_CHK;
                when S_TXB_CHK =>
                    if h_rdata(9) = '0' then
                        st <= S_TXB_WR;
                    else
                        st <= S_TXB_POLL;
                    end if;
                when S_TXB_WR =>
                    h_addr <= "00000"; h_wdata <= txb_data; h_en <= '1'; h_wr <= '1';
                    st <= ret2_st;

                -- wait for TX empty (reg1 bit8, 20 ms cap) then 600 us drain
                when S_WTE_POLL =>
                    h_addr <= "00001"; h_en <= '1';
                    st <= S_WTE_W2;
                when S_WTE_W2 =>
                    st <= S_WTE_CHK;
                when S_WTE_CHK =>
                    if h_rdata(8) = '1' or to_cnt = 0 then
                        delay_cnt <= US600;
                        st <= S_DELAY;   -- ret_st holds the continuation
                    else
                        to_cnt <= to_cnt - 1;
                        st <= S_WTE_POLL;
                    end if;

                ----------------------------------------------------------------
                -- STATUS $53 : 'A' , 'C' , status block + ck
                ----------------------------------------------------------------
                when S_ST_A =>
                    txb_data <= x"41"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_ST_C; st <= S_TXB_POLL;
                when S_ST_C =>
                    delay_cnt <= US250;
                    st <= S_DELAY; ret_st <= S_ST_GAP;
                when S_ST_GAP =>
                    txb_data <= x"43"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_ST_LOOP; st <= S_TXB_POLL;
                    idx <= 0; cksum <= (others => '0');
                    delay_cnt <= US250;
                when S_ST_LOOP =>
                    if delay_cnt /= 0 then
                        delay_cnt <= delay_cnt - 1;   -- 250 us gap before data
                    elsif idx = 5 then
                        to_cnt <= MS20; ret_st <= S_DONE; st <= S_WTE_POLL;
                    else
                        case idx is
                            when 0 => v_b := stat_b0;
                            when 1 => v_b := x"FF";
                            when 2 => v_b := x"E0";
                            when 3 => v_b := x"00";
                            when others => v_b := std_logic_vector(cksum);
                        end case;
                        txb_data <= v_b;
                        if idx < 4 then
                            cksum <= add_ck(cksum, unsigned(v_b));
                        end if;
                        idx <= idx + 1;
                        ret2_st <= S_ST_LOOP; st <= S_TXB_POLL;
                    end if;

                ----------------------------------------------------------------
                -- READ $52 : 'A' , 'C' , sector data + ck   (or 'A' , 'E')
                ----------------------------------------------------------------
                when S_RD_A =>
                    disk_act <= '1';
                    txb_data <= x"41"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    if rd_valid = '1' then
                        ret_st <= S_RD_C;
                    else
                        ret_st <= S_RD_ERR;
                    end if;
                    st <= S_TXB_POLL;
                when S_RD_ERR =>
                    delay_cnt <= US250; ret_st <= S_E_TX; st <= S_DELAY;
                when S_RD_C =>
                    delay_cnt <= US250; ret_st <= S_RD_GAP; st <= S_DELAY;
                when S_RD_GAP =>
                    txb_data <= x"43"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_RD_FETCH; st <= S_TXB_POLL;
                    idx <= 0; cksum <= (others => '0');
                    delay_cnt <= US250;
                when S_RD_FETCH =>
                    if delay_cnt /= 0 then
                        delay_cnt <= delay_cnt - 1;   -- 250 us gap before data
                    elsif idx = sec_len then
                        st <= S_RD_CK;
                    elsif is_xex = '1' and sector <= XEX_BLDCNT then
                        v_lidx := (to_integer(sector) - 1) * 128 + idx;
                        if v_lidx = XEX_REMLO_OFF then
                            cur_byte <= std_logic_vector(file_size(7 downto 0));
                        elsif v_lidx = XEX_REMMID_OFF then
                            cur_byte <= std_logic_vector(file_size(15 downto 8));
                        elsif v_lidx = XEX_REMHI_OFF then
                            cur_byte <= std_logic_vector(file_size(23 downto 16));
                        else
                            cur_byte <= XEX_LOADER_IMG(v_lidx);
                        end if;
                        st <= S_RD_TX;
                    elsif is_xex = '1' then
                        v_off := shift_left(resize(sector, 24) - XEX_FIRSTSEC, 7) + idx;
                        if v_off >= file_size then
                            cur_byte <= x"00";        -- zero-pad final sector
                            st <= S_RD_TX;
                        else
                            cur_off <= v_off;
                            srq <= '1'; swe <= '0';
                            saddr <= std_logic_vector(v_off(22 downto 1));
                            sbe <= "11";
                            st <= S_RD_WAIT;
                        end if;
                    else
                        v_off := sec_off + idx;
                        cur_off <= v_off;
                        srq <= '1'; swe <= '0';
                        saddr <= std_logic_vector(v_off(22 downto 1));
                        sbe <= "11";
                        st <= S_RD_WAIT;
                    end if;
                when S_RD_WAIT =>
                    if srv_ack = '1' then
                        if cur_off(0) = '1' then
                            cur_byte <= st_rdata(15 downto 8);
                        else
                            cur_byte <= st_rdata(7 downto 0);
                        end if;
                        st <= S_RD_TX;
                    end if;
                when S_RD_TX =>
                    txb_data <= cur_byte;
                    cksum <= add_ck(cksum, unsigned(cur_byte));
                    idx <= idx + 1;
                    ret2_st <= S_RD_FETCH; st <= S_TXB_POLL;
                when S_RD_CK =>
                    txb_data <= std_logic_vector(cksum);
                    ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_DONE; st <= S_TXB_POLL;

                ----------------------------------------------------------------
                -- WRITE $50/$57 : 'A' , frame in , 'A' , 'C'   (storage only)
                ----------------------------------------------------------------
                when S_WR_A =>
                    disk_act <= '1';
                    txb_data <= x"41"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_WR_RXPOLL; st <= S_TXB_POLL;
                    idx <= 0; cksum <= (others => '0');
                when S_WR_RXPOLL =>
                    to_cnt <= MS100;
                    h_addr <= "00011"; h_en <= '1';
                    st <= S_WR_RXW2;
                when S_WR_RXW2 =>
                    st <= S_WR_RXCHK;
                when S_WR_RXCHK =>
                    if h_rdata(8) = '0' then
                        h_addr <= "00010"; h_en <= '1';   -- pop one byte
                        st <= S_WR_RXPOP;
                    elsif to_cnt = 0 then
                        st <= S_WR_NAK;
                    else
                        to_cnt <= to_cnt - 1;
                        h_addr <= "00011"; h_en <= '1';
                        st <= S_WR_RXW2;
                    end if;
                when S_WR_RXPOP =>
                    st <= S_WR_RXGOT;
                when S_WR_RXGOT =>
                    if idx < sec_len then
                        wbuf(idx) <= h_rdata(7 downto 0);
                        cksum <= add_ck(cksum, unsigned(h_rdata(7 downto 0)));
                        idx <= idx + 1;
                        st <= S_WR_RXPOLL;
                    else
                        if unsigned(h_rdata(7 downto 0)) /= cksum then
                            st <= S_WR_NAK;
                        elsif is_xex = '1' or rd_valid = '0' then
                            st <= S_WR_ERR;
                        else
                            idx <= 0;
                            st <= S_WR_COMMIT;
                        end if;
                    end if;
                when S_WR_COMMIT =>
                    if idx = sec_len then
                        delay_cnt <= US250; ret_st <= S_WR_A2; st <= S_DELAY;
                    else
                        v_off := sec_off + idx;
                        cur_off <= v_off;
                        srq <= '1'; swe <= '1';
                        saddr <= std_logic_vector(v_off(22 downto 1));
                        swdata <= wbuf(idx) & wbuf(idx);
                        if v_off(0) = '1' then
                            sbe <= "10";
                        else
                            sbe <= "01";
                        end if;
                        st <= S_WR_CWAIT;
                    end if;
                when S_WR_CWAIT =>
                    if srv_ack = '1' then
                        idx <= idx + 1;
                        st <= S_WR_COMMIT;
                    end if;
                when S_WR_A2 =>
                    txb_data <= x"41"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_WR_GAP; st <= S_TXB_POLL;
                when S_WR_GAP =>
                    delay_cnt <= US250; ret_st <= S_WR_C; st <= S_DELAY;
                when S_WR_C =>
                    txb_data <= x"43"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_DONE; st <= S_TXB_POLL;
                when S_WR_NAK =>
                    delay_cnt <= US250; ret_st <= S_NAK_TX; st <= S_DELAY;
                when S_WR_ERR =>
                    delay_cnt <= US250; ret_st <= S_E_TX; st <= S_DELAY;

                when S_NAK_TX =>
                    txb_data <= x"4E"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_DONE; st <= S_TXB_POLL;
                when S_E_TX =>
                    txb_data <= x"45"; ret2_st <= S_WTE_POLL; to_cnt <= MS20;
                    ret_st <= S_DONE; st <= S_TXB_POLL;

                when S_DONE =>
                    st <= S_IDLE;

                when others =>
                    st <= S_IDLE;
                end case;
            end if;
        end if;
    end process;

    ------------------------------------------------------------------------
    -- the serial engine (same-domain: POKEY tick and SIO pins direct)
    ------------------------------------------------------------------------
    handler : entity work.sio_handler
    port map (
        CLK          => clk,
        RESET_N      => reset_n,
        POKEY_ENABLE => pokey_enable,

        ADDR         => h_addr,
        CPU_DATA_IN  => h_wdata,
        EN           => h_en,
        WR_EN        => h_wr,
        DATA_OUT     => h_rdata,

        SIO_DATA_IN  => sio_rxd,
        SIO_COMMAND  => sio_command,
        SIO_DATA_OUT => sio_txd,
        SIO_CLK_OUT  => sio_clock,

        SIO_CMD_BYTES  => cmd_bytes,
        SIO_CMD_STATUS => cmd_status,
        SIO_CMD_SEQ    => cmd_seq,
        SIO_CMD_ACK    => cmd_ack
    );

end rtl;
