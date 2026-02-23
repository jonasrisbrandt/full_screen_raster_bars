; main.s
; Amiga 500 OCS PAL - IRQ split motor (double buffered linebuf + copper segments)
; vasm mot syntax, hunk exe, shell-friendly demo skeleton
;
; Layers:
; 1) effect/render      -> writes logical line buffer (256 COLOR00 values)
; 2) copper packer      -> copies line buffer into top/bottom copper color words
; 3) runtime/sync       -> VBL + COPER IRQ, page swap, copper split jump

        xdef _start

; ------------------------------------------------------------
; Custom registers (CPU addresses)
; ------------------------------------------------------------
COP1LCH     equ $dff080
COP1LCL     equ $dff082
COPJMP1     equ $dff088
DIWSTRT     equ $dff08e
DIWSTOP     equ $dff090
DDFSTRT     equ $dff092
DDFSTOP     equ $dff094
DMACONR     equ $dff002
DMACON      equ $dff096
INTENAR     equ $dff01c
INTENA      equ $dff09a
INTREQ      equ $dff09c
INTREQR     equ $dff01e
BPLCON0     equ $dff100
BPL1PTH     equ $dff0e0
BPL1PTL     equ $dff0e2
BPL2PTH     equ $dff0e4
BPL2PTL     equ $dff0e6
BPL3PTH     equ $dff0e8
BPL3PTL     equ $dff0ea
BPL4PTH     equ $dff0ec
BPL4PTL     equ $dff0ee
BPL5PTH     equ $dff0f0
BPL5PTL     equ $dff0f2
BPL1MOD     equ $dff108
BPL2MOD     equ $dff10a
COLOR00A    equ $dff180
COLOR01A    equ $dff182
CIAA_PRA    equ $bfe001      ; bit 6 = left mouse, active low

LVL3_VECTOR equ $0000006c     ; level 3 autovector

; ------------------------------------------------------------
; Copper MOVE register offsets (copperlist words)
; ------------------------------------------------------------
COP_BPLCON0 equ $0100
COP_DIWSTRT equ $008e
COP_DIWSTOP equ $0090
COP_DDFSTRT equ $0092
COP_DDFSTOP equ $0094
COP_INTREQ  equ $009c
COP_COLOR00 equ $0180

; ------------------------------------------------------------
; DMA / INT bits
; ------------------------------------------------------------
DMAF_SETCLR equ $8000
DMAF_MASTER equ $0200
DMAF_BPLEN  equ $0100
DMAF_COPPER equ $0080
DMAF_RASTER equ $0020

INTF_SETCLR equ $8000
INTF_INTEN  equ $4000
INTF_COPER  equ $0010
INTF_VERTB  equ $0020

; ------------------------------------------------------------
; Engine / display config
; ------------------------------------------------------------
LOGICAL_LINES    equ 256       ; logical line buffer height
BEAM_TOP_Y       equ $2c       ; PAL visible top in many setups
TOP_LINES        equ (256-BEAM_TOP_Y)
BOTTOM_LINES     equ (LOGICAL_LINES-TOP_LINES)
SPLIT_IRQ_Y      equ $ff       ; trigger split IRQ near end of line 255

DIW_VSTART       equ BEAM_TOP_Y
DIW_VSTOP        equ BEAM_TOP_Y
DIW_STRT_VAL     equ ((DIW_VSTART*256)+$81)
DIW_STOP_VAL     equ ((DIW_VSTOP*256)+$c1)
DDF_STRT_VAL     equ $0038
DDF_STOP_VAL     equ $00d0

BG_COLOR         equ $002
LOGO_BITPLANES   equ 4
LOGO_BPLCON0     equ ((LOGO_BITPLANES*$1000)+$0200)
LOGO_LOAD_COLORS equ ((1<<LOGO_BITPLANES)-1)  ; load COLOR01..COLOR(2^bpl-1)

; ------------------------------------------------------------
; Simple demo effect config (replace later with your own renderer)
; Motion = wave1 + wave2
; ------------------------------------------------------------
FLOW_BASE_Y      equ 128
WAVE1_PHASE0     equ $0000
WAVE1_SPEED      equ $0220      ; 8.8 phase step / frame
WAVE1_AMP        equ $0300      ; 8.8 amplitude scale
WAVE2_PHASE0     equ $5000
WAVE2_SPEED      equ $0160      ; 8.8 phase step / frame
WAVE2_AMP        equ $0200      ; 8.8 amplitude scale
NUM_BARS         equ 16
BAR_MAX_STEPS    equ 28
BAR_TIME_OFF     equ $0800      ; phase offset between adjacent bars (8.8 phase domain)
BAR_CURVE_LEN    equ 32
DEPTH_TINT_ENABLE equ 0         ; 0=off (exact pre-tint behavior), 1=blend back bars to BG
DEPTH_BACK_W     equ 10         ; used only when DEPTH_TINT_ENABLE=1

; bar record layout
BAR_BASE_COLOR   equ 0
BAR_WIDTH        equ 2
BAR_PHASE_OFF    equ 4
BAR_PAL_PTR      equ 6
BAR_REC_SIZE     equ 10

        section code,code

; ============================================================
; Entry / runtime init
; ============================================================
_start:
        ; Save a minimal set of system-visible state for restore.
        move.w  BPLCON0,old_bplcon0
        move.w  DIWSTRT,old_diwstrt
        move.w  DIWSTOP,old_diwstop
        move.w  DDFSTRT,old_ddfstrt
        move.w  DDFSTOP,old_ddfstop
        move.w  COLOR00A,old_color00
        move.w  COP1LCH,old_cop1h
        move.w  COP1LCL,old_cop1l
        move.w  INTENAR,old_intena
        move.w  DMACONR,old_dmacon
        move.l  LVL3_VECTOR,old_level3_vector

        ; Hard stop before takeover.
        move.w  #$7fff,INTENA
        move.w  #$7fff,INTREQ
        move.w  #$7fff,DMACON

        ; Safe no-bitplane display setup.
        move.w  #$0200,BPLCON0
        move.w  #DIW_STRT_VAL,DIWSTRT
        move.w  #DIW_STOP_VAL,DIWSTOP
        move.w  #DDF_STRT_VAL,DDFSTRT
        move.w  #DDF_STOP_VAL,DDFSTOP
        move.w  #BG_COLOR,COLOR00A

        bsr     engine_init_state
        bsr     init_bars
        bsr     init_logo_palette
        bsr     init_logo_bitplanes

        ; Prime both pages before enabling DMA/IRQs.
        move.l  eng_front_linebuf,a0
        bsr     render_linebuf
        move.l  eng_front_linebuf,a0
        move.l  eng_front_top_colors,a1
        move.l  eng_front_bottom_colors,a2
        bsr     pack_linebuf_to_copper

        move.l  eng_back_linebuf,a0
        bsr     render_linebuf
        move.l  eng_back_linebuf,a0
        move.l  eng_back_top_colors,a1
        move.l  eng_back_bottom_colors,a2
        bsr     pack_linebuf_to_copper

        ; Install level 3 IRQ handler.
        move.l  #level3_irq,LVL3_VECTOR

        ; Initial front copper pointers.
        move.l  eng_front_bottom_list,d0
        move.l  d0,irq_bottom_ptr
        move.l  eng_front_top_list,d0
        move.w  d0,COP1LCL
        swap    d0
        move.w  d0,COP1LCH
        move.w  #0,COPJMP1
        move.w  #LOGO_BPLCON0,BPLCON0

        ; Enable DMA and IRQ sources used by the engine.
        move.w  #(DMAF_SETCLR|DMAF_MASTER|DMAF_BPLEN|DMAF_COPPER),DMACON
        move.w  #$7fff,INTREQ
        move.w  #(INTF_SETCLR|INTF_INTEN|INTF_VERTB|INTF_COPER),INTENA

; ============================================================
; Main loop
; ============================================================
main_loop:
        move.l  frame_counter,d7

.wait_frame:
        btst    #6,CIAA_PRA
        beq     exit_demo
        cmp.l   frame_counter,d7
        beq.s   .wait_frame

        ; Build next frame into back buffers, then request vblank commit.
        move.l  eng_back_linebuf,a0
        bsr     render_linebuf
        move.l  eng_back_linebuf,a0
        move.l  eng_back_top_colors,a1
        move.l  eng_back_bottom_colors,a2
        bsr     pack_linebuf_to_copper
        move.b  #1,swap_pending

        bra     main_loop

; ============================================================
; Runtime/sync layer
; ============================================================
; Level 3 sources used here:
; - VERTB: frame boundary, optional pointer swap, arm top segment
; - COPER: split point, jump copper to bottom segment
level3_irq:
        movem.l d0-d3/a0-a1,-(sp)

        move.w  INTREQR,d0

        ; Split IRQ from copper (raster split trigger).
        move.w  d0,d1
        andi.w  #INTF_COPER,d1
        beq.s   .no_coper
        move.w  #INTF_COPER,INTREQ

        move.l  irq_bottom_ptr,d2
        move.w  d2,COP1LCL
        swap    d2
        move.w  d2,COP1LCH
        move.w  #0,COPJMP1
.no_coper:

        ; VBlank IRQ: commit pending swap and start top segment for new frame.
        move.w  d0,d1
        andi.w  #INTF_VERTB,d1
        beq.s   .done
        move.w  #INTF_VERTB,INTREQ

        tst.b   swap_pending
        beq.s   .no_swap
        bsr     irq_swap_front_back
        clr.b   swap_pending
.no_swap:
        ; Bitplane DMA increments BPLxPT while fetching.
        ; Re-arm static logo pointers each vblank before new frame start.
        bsr     init_logo_bitplanes

        move.l  eng_front_bottom_list,d2
        move.l  d2,irq_bottom_ptr

        move.l  eng_front_top_list,d2
        move.w  d2,COP1LCL
        swap    d2
        move.w  d2,COP1LCH
        move.w  #0,COPJMP1

        addq.l  #1,frame_counter

.done:
        movem.l (sp)+,d0-d3/a0-a1
        rte

; Swap front/back pointers only at vblank commit point.
irq_swap_front_back:
        move.l  eng_front_linebuf,d0
        move.l  eng_back_linebuf,d1
        move.l  d1,eng_front_linebuf
        move.l  d0,eng_back_linebuf

        move.l  eng_front_top_list,d0
        move.l  eng_back_top_list,d1
        move.l  d1,eng_front_top_list
        move.l  d0,eng_back_top_list

        move.l  eng_front_bottom_list,d0
        move.l  eng_back_bottom_list,d1
        move.l  d1,eng_front_bottom_list
        move.l  d0,eng_back_bottom_list

        move.l  eng_front_top_colors,d0
        move.l  eng_back_top_colors,d1
        move.l  d1,eng_front_top_colors
        move.l  d0,eng_back_top_colors

        move.l  eng_front_bottom_colors,d0
        move.l  eng_back_bottom_colors,d1
        move.l  d1,eng_front_bottom_colors
        move.l  d0,eng_back_bottom_colors
        rts

; ============================================================
; Effect/render layer (writes logical line buffer)
; ============================================================
; in:  a0 = line buffer base (LOGICAL_LINES words)
render_linebuf:
        move.l  a0,a4

        ; Clear to background.
        move.l  a0,a1
        move.w  #LOGICAL_LINES-1,d7
.clear_loop:
        move.w  #BG_COLOR,(a1)+
        dbra    d7,.clear_loop

        ; Update shared time phases once per frame.
        move.w  phase_a,d0
        add.w   #WAVE1_SPEED,d0
        move.w  d0,phase_a
        move.w  phase_b,d1
        add.w   #WAVE2_SPEED,d1
        move.w  d1,phase_b

        ; Render bars in fixed back->front order (stable z-index).
        lea     sintab,a6
        lea     bars,a5
        move.w  #NUM_BARS-1,d7
.bar_loop:
        ; center = base + wave1(t+off) + wave2(t+off)
        move.w  phase_a,d0
        add.w   BAR_PHASE_OFF(a5),d0
        bsr     sample_sine_fp         ; d2 = sine1 in 8.8
        ext.l   d2
        muls.w  #WAVE1_AMP,d2
        asr.l   #8,d2
        asr.l   #8,d2
        move.l  d2,d5

        move.w  phase_b,d0
        add.w   BAR_PHASE_OFF(a5),d0
        bsr     sample_sine_fp         ; d2 = sine2 in 8.8
        ext.l   d2
        muls.w  #WAVE2_AMP,d2
        asr.l   #8,d2
        asr.l   #8,d2
        add.l   d2,d5

        move.w  #FLOW_BASE_Y,d4
        add.w   d5,d4

        ; Draw bar with per-bar width and prebuilt palette.
        move.w  BAR_WIDTH(a5),d6
        move.w  d6,d1
        lsr.w   #1,d1
        sub.w   d1,d4
        move.l  BAR_PAL_PTR(a5),a1
        subq.w  #1,d6
.draw_bar_loop:
        move.w  (a1)+,d3
        move.w  d4,d0
        bmi.s   .skip_px
        cmpi.w  #LOGICAL_LINES-1,d0
        bhi.s   .skip_px
        add.w   d0,d0
        move.w  d3,0(a4,d0.w)
.skip_px:
        addq.w  #1,d4
        dbra    d6,.draw_bar_loop

        lea     BAR_REC_SIZE(a5),a5
        dbra    d7,.bar_loop
        rts

; ============================================================
; Copper packer layer
; ============================================================
; in:
;   a0 = logical linebuf base
;   a1 = back top-segment color word pointer (first COLOR00 data word)
;   a2 = back bottom-segment color word pointer
pack_linebuf_to_copper:
        ; top segment gets logical lines 0 .. TOP_LINES-1
        move.w  #TOP_LINES-1,d7
.pack_top:
        move.w  (a0)+,(a1)
        lea     8(a1),a1
        dbra    d7,.pack_top

        ; bottom segment gets logical lines TOP_LINES .. 255
        move.w  #BOTTOM_LINES-1,d7
.pack_bottom:
        move.w  (a0)+,(a2)
        lea     8(a2),a2
        dbra    d7,.pack_bottom
        rts

; ============================================================
; Helpers
; ============================================================
engine_init_state:
        lea     linebuf_a,a0
        move.l  a0,eng_front_linebuf
        lea     linebuf_b,a0
        move.l  a0,eng_back_linebuf

        lea     copper_top_a,a0
        move.l  a0,eng_front_top_list
        lea     copper_top_b,a0
        move.l  a0,eng_back_top_list

        lea     copper_bottom_a,a0
        move.l  a0,eng_front_bottom_list
        lea     copper_bottom_b,a0
        move.l  a0,eng_back_bottom_list

        lea     top_a_line0+6,a0
        move.l  a0,eng_front_top_colors
        lea     top_b_line0+6,a0
        move.l  a0,eng_back_top_colors

        lea     bottom_a_line0+6,a0
        move.l  a0,eng_front_bottom_colors
        lea     bottom_b_line0+6,a0
        move.l  a0,eng_back_bottom_colors

        move.w  #TOP_LINES,eng_split_line
        clr.b   swap_pending
        clr.l   frame_counter
        move.w  #WAVE1_PHASE0,phase_a
        move.w  #WAVE2_PHASE0,phase_b
        rts

; Install palette entries for bitmap colors.
; COLOR00 is reserved for rasterbars, so load COLOR01.. only.
init_logo_palette:
        lea     logo_palette+2,a0
        lea     COLOR01A,a1
        move.w  #LOGO_LOAD_COLORS-1,d7
.pal_loop:
        move.w  (a0)+,(a1)
        addq.l  #2,a1
        dbra    d7,.pal_loop
        rts

; Program static bitplane pointers for the imported logo bitmap.
init_logo_bitplanes:
        lea     logo_bpl0,a0
        move.l  a0,d0
        move.w  d0,BPL1PTL
        swap    d0
        move.w  d0,BPL1PTH

        lea     logo_bpl1,a0
        move.l  a0,d0
        move.w  d0,BPL2PTL
        swap    d0
        move.w  d0,BPL2PTH

        lea     logo_bpl2,a0
        move.l  a0,d0
        move.w  d0,BPL3PTL
        swap    d0
        move.w  d0,BPL3PTH

        lea     logo_bpl3,a0
        move.l  a0,d0
        move.w  d0,BPL4PTL
        swap    d0
        move.w  d0,BPL4PTH

        clr.w   BPL1MOD
        clr.w   BPL2MOD
        rts

; one-time bar init:
; - clamps width to [1..BAR_MAX_STEPS]
; - builds per-bar gradient from base color + width
init_bars:
        lea     bars,a5
        lea     bar_curve,a6
        move.w  #NUM_BARS-1,d7
.bar_init_loop:
        move.w  BAR_WIDTH(a5),d5
        cmpi.w  #1,d5
        bge.s   .w_ge_1
        moveq   #1,d5
.w_ge_1:
        cmpi.w  #BAR_MAX_STEPS,d5
        ble.s   .w_ok
        move.w  #BAR_MAX_STEPS,d5
.w_ok:
        move.w  d5,BAR_WIDTH(a5)

        move.w  BAR_BASE_COLOR(a5),d6
        moveq   #DEPTH_TINT_ENABLE,d1
        beq.s   .no_depth_tint
        ; Optional depth tint: farther-back bars blend more towards BG_COLOR.
        move.w  #NUM_BARS-1,d0
        sub.w   d7,d0                   ; idx = 0..NUM_BARS-1
        mulu.w  #(16-DEPTH_BACK_W),d0
        divu.w  #NUM_BARS-1,d0
        addi.w  #DEPTH_BACK_W,d0        ; base weight 0..16
        bsr     blend_base_bg
.no_depth_tint:
        move.l  BAR_PAL_PTR(a5),a0
        move.w  d5,d4
        subq.w  #1,d4               ; width_minus_1
        move.w  d5,d2
        subq.w  #1,d2               ; dbra count
        moveq   #0,d3               ; i

        tst.w   d4
        beq.s   .single_step
.step_loop:
        moveq   #0,d0
        move.w  d3,d0
        mulu.w  #BAR_CURVE_LEN-1,d0
        divu.w  d4,d0               ; quotient -> low word
        andi.w  #$00ff,d0
        moveq   #0,d1
        move.b  0(a6,d0.w),d1
        move.w  d1,d0
        ; scale_base_color clobbers d1-d4, so preserve step-loop state.
        movem.w d2-d4,-(sp)
        bsr     scale_base_color
        movem.w (sp)+,d2-d4
        move.w  d1,(a0)+
        addq.w  #1,d3
        dbra    d2,.step_loop
        bra.s   .fill_tail

.single_step:
        moveq   #16,d0
        bsr     scale_base_color
        move.w  d1,(a0)+

.fill_tail:
        move.w  #BAR_MAX_STEPS,d0
        sub.w   d5,d0
        ble.s   .next_bar
        subq.w  #1,d0
.tail_loop:
        move.w  #BG_COLOR,(a0)+
        dbra    d0,.tail_loop

.next_bar:
        lea     BAR_REC_SIZE(a5),a5
        dbra    d7,.bar_init_loop
        rts

; in: d6=$0rgb base, d0=factor 0..16
; out: d1=scaled $0rgb
scale_base_color:
        move.w  d0,d4

        move.w  d6,d1
        lsr.w   #8,d1
        andi.w  #$000f,d1
        mulu.w  d4,d1
        addi.w  #8,d1
        lsr.w   #4,d1
        andi.w  #$000f,d1

        move.w  d6,d2
        lsr.w   #4,d2
        andi.w  #$000f,d2
        mulu.w  d4,d2
        addi.w  #8,d2
        lsr.w   #4,d2
        andi.w  #$000f,d2

        move.w  d6,d3
        andi.w  #$000f,d3
        mulu.w  d4,d3
        addi.w  #8,d3
        lsr.w   #4,d3
        andi.w  #$000f,d3

        lsl.w   #8,d1
        lsl.w   #4,d2
        or.w    d2,d1
        or.w    d3,d1
        rts

; in:  d6 = base color ($0rgb)
;      d0 = base weight (0..16)
; out: d6 = blended color towards BG_COLOR
blend_base_bg:
        move.w  d0,d5                  ; w_base
        moveq   #16,d4
        sub.w   d5,d4                  ; w_bg

        ; r
        move.w  d6,d1
        lsr.w   #8,d1
        andi.w  #$000f,d1
        mulu.w  d5,d1
        move.w  #BG_COLOR,d2
        lsr.w   #8,d2
        andi.w  #$000f,d2
        mulu.w  d4,d2
        add.w   d2,d1
        addi.w  #8,d1
        lsr.w   #4,d1
        andi.w  #$000f,d1

        ; g
        move.w  d6,d2
        lsr.w   #4,d2
        andi.w  #$000f,d2
        mulu.w  d5,d2
        move.w  #BG_COLOR,d3
        lsr.w   #4,d3
        andi.w  #$000f,d3
        mulu.w  d4,d3
        add.w   d3,d2
        addi.w  #8,d2
        lsr.w   #4,d2
        andi.w  #$000f,d2

        ; b
        move.w  d6,d3
        andi.w  #$000f,d3
        mulu.w  d5,d3
        move.w  #BG_COLOR,d0
        andi.w  #$000f,d0
        mulu.w  d4,d0
        add.w   d0,d3
        addi.w  #8,d3
        lsr.w   #4,d3
        andi.w  #$000f,d3

        lsl.w   #8,d1
        lsl.w   #4,d2
        or.w    d2,d1
        or.w    d3,d1
        move.w  d1,d6
        rts

; linear interpolation from 256-word sine table
; in:  d0 = phase 8.8, a6 = sintab
; out: d2 = sine 8.8
sample_sine_fp:
        move.w  d0,d1
        andi.w  #$00ff,d0
        lsr.w   #8,d1
        andi.w  #$00ff,d1
        add.w   d1,d1

        move.w  0(a6,d1.w),d3
        addq.w  #2,d1
        andi.w  #$01fe,d1
        move.w  0(a6,d1.w),d2
        sub.w   d3,d2
        muls.w  d0,d2

        ext.l   d3
        asl.l   #8,d3
        add.l   d2,d3
        move.w  d3,d2
        rts

; ============================================================
; Exit / restore
; ============================================================
exit_demo:
        move.w  #$7fff,INTENA
        move.w  #$7fff,INTREQ
        move.w  #$7fff,DMACON

        move.l  old_level3_vector,LVL3_VECTOR

        ; Restore copper pointer and key display regs.
        move.w  old_cop1l,COP1LCL
        move.w  old_cop1h,COP1LCH
        move.w  #0,COPJMP1

        move.w  old_bplcon0,BPLCON0
        move.w  old_diwstrt,DIWSTRT
        move.w  old_diwstop,DIWSTOP
        move.w  old_ddfstrt,DDFSTRT
        move.w  old_ddfstop,DDFSTOP
        move.w  old_color00,COLOR00A

        ; Restore enabled int/dma masks as a reasonable shell return.
        move.w  #$7fff,INTENA
        move.w  #$7fff,DMACON

        move.w  old_intena,d0
        andi.w  #$7fff,d0
        or.w    #INTF_SETCLR,d0
        move.w  d0,INTENA

        move.w  old_dmacon,d0
        andi.w  #$7fff,d0
        or.w    #DMAF_SETCLR,d0
        move.w  d0,DMACON
        rts

        section data,data
        even

; shape curve used to synthesize per-bar gradients (0..16)
bar_curve:
        dc.b 1,1,2,2,3,4,5,6,7,8,9,10,11,12,13,14,16,14,13,12,11,10,9,8,7,6,5,4,3,2,1,1
        even

; bars: base color, width, phase offset, palette pointer
; order is back -> front to keep stable z-index.
bars:
        dc.w $13a,24,(0*BAR_TIME_OFF)
        dc.l bar1_palette
        dc.w $15c,24,(1*BAR_TIME_OFF)
        dc.l bar2_palette
        dc.w $17e,24,(2*BAR_TIME_OFF)
        dc.l bar3_palette
        dc.w $1af,24,(3*BAR_TIME_OFF)
        dc.l bar4_palette
        dc.w $3bf,24,(4*BAR_TIME_OFF)
        dc.l bar5_palette
        dc.w $5cf,24,(5*BAR_TIME_OFF)
        dc.l bar6_palette
        dc.w $7df,24,(6*BAR_TIME_OFF)
        dc.l bar7_palette
        dc.w $9ef,24,(7*BAR_TIME_OFF)
        dc.l bar8_palette
        dc.w $bfb,24,(8*BAR_TIME_OFF)
        dc.l bar9_palette
        dc.w $df7,24,(9*BAR_TIME_OFF)
        dc.l bar10_palette
        dc.w $ff3,24,(10*BAR_TIME_OFF)
        dc.l bar11_palette
        dc.w $fd2,24,(11*BAR_TIME_OFF)
        dc.l bar12_palette
        dc.w $f91,24,(12*BAR_TIME_OFF)
        dc.l bar13_palette
        dc.w $f59,24,(13*BAR_TIME_OFF)
        dc.l bar14_palette
        dc.w $f3c,24,(14*BAR_TIME_OFF)
        dc.l bar15_palette
        dc.w $d2f,24,(15*BAR_TIME_OFF)
        dc.l bar16_palette

; signed sine table (256 words), range ~ -24..+24
sintab:
        dc.w 0,1,1,2,2,3,4,4,5,5,6,6,7,8,8,9
        dc.w 9,10,10,11,11,12,12,13,13,14,14,15,15,16,16,17
        dc.w 17,17,18,18,19,19,19,20,20,20,21,21,21,21,22,22
        dc.w 22,22,23,23,23,23,23,23,24,24,24,24,24,24,24,24
        dc.w 24,24,24,24,24,24,24,24,24,23,23,23,23,23,23,22
        dc.w 22,22,22,21,21,21,21,20,20,20,19,19,19,18,18,17
        dc.w 17,17,16,16,15,15,14,14,13,13,12,12,11,11,10,10
        dc.w 9,9,8,8,7,6,6,5,5,4,4,3,2,2,1,1
        dc.w 0,-1,-1,-2,-2,-3,-4,-4,-5,-5,-6,-6,-7,-8,-8,-9
        dc.w -9,-10,-10,-11,-11,-12,-12,-13,-13,-14,-14,-15,-15,-16,-16,-17
        dc.w -17,-17,-18,-18,-19,-19,-19,-20,-20,-20,-21,-21,-21,-21,-22,-22
        dc.w -22,-22,-23,-23,-23,-23,-23,-23,-24,-24,-24,-24,-24,-24,-24,-24
        dc.w -24,-24,-24,-24,-24,-24,-24,-24,-24,-23,-23,-23,-23,-23,-23,-22
        dc.w -22,-22,-22,-21,-21,-21,-21,-20,-20,-20,-19,-19,-19,-18,-18,-17
        dc.w -17,-17,-16,-16,-15,-15,-14,-14,-13,-13,-12,-12,-11,-11,-10,-10
        dc.w -9,-9,-8,-8,-7,-6,-6,-5,-5,-4,-4,-3,-2,-2,-1,-1

        include "../build/assets/logo_pal.asm"

        section bss,bss
        even

; Engine state / pointers (explicit front/back structure)
eng_front_linebuf:       ds.l 1
eng_back_linebuf:        ds.l 1
eng_front_top_list:      ds.l 1
eng_back_top_list:       ds.l 1
eng_front_bottom_list:   ds.l 1
eng_back_bottom_list:    ds.l 1
eng_front_top_colors:    ds.l 1
eng_back_top_colors:     ds.l 1
eng_front_bottom_colors: ds.l 1
eng_back_bottom_colors:  ds.l 1
eng_split_line:          ds.w 1

swap_pending:            ds.b 1
                         ds.b 1
frame_counter:           ds.l 1
irq_bottom_ptr:          ds.l 1
phase_a:                 ds.w 1
phase_b:                 ds.w 1

; Restore state
old_level3_vector:       ds.l 1
old_bplcon0:             ds.w 1
old_diwstrt:             ds.w 1
old_diwstop:             ds.w 1
old_ddfstrt:             ds.w 1
old_ddfstop:             ds.w 1
old_color00:             ds.w 1
old_cop1h:               ds.w 1
old_cop1l:               ds.w 1
old_intena:              ds.w 1
old_dmacon:              ds.w 1

; Double-buffered logical line buffers
linebuf_a:               ds.w LOGICAL_LINES
linebuf_b:               ds.w LOGICAL_LINES

; Per-bar gradients (built once at start)
bar1_palette:            ds.w BAR_MAX_STEPS
bar2_palette:            ds.w BAR_MAX_STEPS
bar3_palette:            ds.w BAR_MAX_STEPS
bar4_palette:            ds.w BAR_MAX_STEPS
bar5_palette:            ds.w BAR_MAX_STEPS
bar6_palette:            ds.w BAR_MAX_STEPS
bar7_palette:            ds.w BAR_MAX_STEPS
bar8_palette:            ds.w BAR_MAX_STEPS
bar9_palette:            ds.w BAR_MAX_STEPS
bar10_palette:           ds.w BAR_MAX_STEPS
bar11_palette:           ds.w BAR_MAX_STEPS
bar12_palette:           ds.w BAR_MAX_STEPS
bar13_palette:           ds.w BAR_MAX_STEPS
bar14_palette:           ds.w BAR_MAX_STEPS
bar15_palette:           ds.w BAR_MAX_STEPS
bar16_palette:           ds.w BAR_MAX_STEPS

        ; Copper lists must be in chip RAM
        section chip,data_c
        even

; ------------------------------------------------------------
; Top copper segment A
; - programs display registers
; - plays logical lines 0..TOP_LINES-1 on beam lines BEAM_TOP_Y..255
; - raises COPER IRQ at split point so ISR can jump to bottom segment
; ------------------------------------------------------------
copper_top_a:
        dc.w    COP_BPLCON0,LOGO_BPLCON0
        dc.w    COP_DIWSTRT,DIW_STRT_VAL
        dc.w    COP_DIWSTOP,DIW_STOP_VAL
        dc.w    COP_DDFSTRT,DDF_STRT_VAL
        dc.w    COP_DDFSTOP,DDF_STOP_VAL
        dc.w    COP_COLOR00,BG_COLOR

top_a_line0:
YTOPA   set BEAM_TOP_Y
        rept TOP_LINES
        dc.w    (YTOPA*256)+$0001,$fffe,COP_COLOR00,$000
YTOPA   set YTOPA+1
        endr

        ; Trigger split IRQ late on line 255.
        dc.w    (SPLIT_IRQ_Y*256)+$00e1,$fffe
        dc.w    COP_INTREQ,(INTF_SETCLR|INTF_COPER)
        dc.w    $ffff,$fffe

; ------------------------------------------------------------
; Top copper segment B
; ------------------------------------------------------------
copper_top_b:
        dc.w    COP_BPLCON0,LOGO_BPLCON0
        dc.w    COP_DIWSTRT,DIW_STRT_VAL
        dc.w    COP_DIWSTOP,DIW_STOP_VAL
        dc.w    COP_DDFSTRT,DDF_STRT_VAL
        dc.w    COP_DDFSTOP,DDF_STOP_VAL
        dc.w    COP_COLOR00,BG_COLOR

top_b_line0:
YTOPB   set BEAM_TOP_Y
        rept TOP_LINES
        dc.w    (YTOPB*256)+$0001,$fffe,COP_COLOR00,$000
YTOPB   set YTOPB+1
        endr

        dc.w    (SPLIT_IRQ_Y*256)+$00e1,$fffe
        dc.w    COP_INTREQ,(INTF_SETCLR|INTF_COPER)
        dc.w    $ffff,$fffe

; ------------------------------------------------------------
; Bottom copper segment A
; - plays logical lines TOP_LINES..255 on beam lines 0..BOTTOM_LINES-1
; ------------------------------------------------------------
copper_bottom_a:
bottom_a_line0:
YBOTA   set 0
        rept BOTTOM_LINES
        dc.w    (YBOTA*256)+$0001,$fffe,COP_COLOR00,$000
YBOTA   set YBOTA+1
        endr

        ; Restore background after active bottom block.
        dc.w    (BOTTOM_LINES*256)+$0001,$fffe,COP_COLOR00,BG_COLOR
        dc.w    $ffff,$fffe

; ------------------------------------------------------------
; Bottom copper segment B
; ------------------------------------------------------------
copper_bottom_b:
bottom_b_line0:
YBOTB   set 0
        rept BOTTOM_LINES
        dc.w    (YBOTB*256)+$0001,$fffe,COP_COLOR00,$000
YBOTB   set YBOTB+1
        endr

        dc.w    (BOTTOM_LINES*256)+$0001,$fffe,COP_COLOR00,BG_COLOR
        dc.w    $ffff,$fffe

; Imported bitmap bitplanes in chip RAM for DMA fetch.
logo_bpl0:
        incbin  "../build/assets/logo_bpl0.bin"
logo_bpl1:
        incbin  "../build/assets/logo_bpl1.bin"
logo_bpl2:
        incbin  "../build/assets/logo_bpl2.bin"
logo_bpl3:
        incbin  "../build/assets/logo_bpl3.bin"
