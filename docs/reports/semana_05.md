# Relatório da Semana 5 — SPI Front-End e PLL Mock

**Projeto:** Hands-on CIExpert — RTL Design Track (`MiniSoC AES`)  
**Autor:** Anderson Pereira  
**Data:** 20/11/2026  
**Referências:** [DV_BlockGuide_MiniSoCAES_v1.0.0.pdf](../references/DV_BlockGuide_MiniSoCAES_v1.0.0.pdf) | [arquitetura_v1.0.md](../architecture/arquitetura_v1.0.md) | [README_SPI.md](../architecture/README_SPI.md)

---

## 1. Implementação do Subsistema `minisoc_spi` (Seções 5 e 6)

O front-end serial foi estruturado de forma modular em [`rtl/minisoc_spi/`](../../rtl/minisoc_spi/), particionando claramente a camada física (`spi_sclk`), a ponte de cruzamento de domínio de clock (CDC) e o banco de registradores CSR no domínio always-on (`clk`, 2 GHz):

| Arquivo | Módulo / Interface | Papel Arquitetural |
| :--- | :--- | :--- |
| [`rtl/minisoc_spi/minisoc_spi_pkg.sv`](../../rtl/minisoc_spi/minisoc_spi_pkg.sv) | `minisoc_spi_pkg` | Endereços CSR de 6 bits (`0x00..0x0F`, `0x3F NOP`), *packed struct* `spi_frame_t` (40 bits), `SPI_FRONTEND_VERSION` (`32'h0001_0000`) e *enums* `aes_mode_e` / `pll_div_sel_e`. |
| [`rtl/minisoc_spi/minisoc_spi_if.sv`](../../rtl/minisoc_spi/minisoc_spi_if.sv) | `minisoc_spi_*_if` | Interfaces SystemVerilog com `modports` dedicados (`minisoc_spi_phy_if`, `minisoc_spi_cdc_if`, `minisoc_spi_csr_if`). |
| [`rtl/minisoc_spi/minisoc_spi_phy.sv`](../../rtl/minisoc_spi/minisoc_spi_phy.sv) | `minisoc_spi_phy` | Camada física **SPI Mode 0** (`CPOL = 0`, `CPHA = 0`), **MSB-first**, frame fixo de **40 bits** (`{RWb[39], ADDR[38:33], RSV[32], DATA[31:0]}`). Amostra `spi_mosi` em `posedge spi_sclk` e atualiza `spi_miso` em `negedge spi_sclk`. |
| [`rtl/minisoc_spi/minisoc_spi_cdc.sv`](../../rtl/minisoc_spi/minisoc_spi_cdc.sv) | `minisoc_spi_cdc` | Ponte CDC de evento de frame completo via inversão de nível (`req_toggle`) + registrador de retenção `rx_frame_hold[39:0]` (*Data-Hold*) e sincronizador **2-FF** (`req_meta`, `req_sync`) para o domínio always-on `clk`. |
| [`rtl/minisoc_spi/minisoc_spi_csr.sv`](../../rtl/minisoc_spi/minisoc_spi_csr.sv) | `minisoc_spi_csr` | Banco de registradores CSR de 32 bits operando no domínio always-on `clk` (2 GHz), garantindo a regra de *bootstrap* (Seção 2.2) enquanto o PLL está desabilitado. |
| [`rtl/minisoc_spi/minisoc_spi.sv`](../../rtl/minisoc_spi/minisoc_spi.sv) | `minisoc_spi` | Wrapper de topo do subsistema SPI conforme a Seção 10 do *Block Guide*. |

### 1.1 Protocolo de Escrita (1 Transação) e Leitura *Out-of-Frame* (2 Transações)
- **Escrita (`RWb = 0`):** Concluída em uma única transação de 40 bits. No 40º `posedge spi_sclk`, o frame completo é capturado em `rx_frame_hold` e `req_toggle` comuta, gerando um pulso `frame_valid` de 1 ciclo em `clk` que grava o CSR alvo (desde que `ADDR != 0x3F` e o endereço seja `R/W`).
- **Leitura (`RWb = 1`):** Concluída em duas transações de 40 bits:
  1. **1ª Transação (Seleção de endereço):** Mestre envia `{1'b1, ADDR[5:0], 1'b0, 32'h0}`; o banco CSR decodifica `ADDR` e registra o valor de 32 bits em `rd_data_hold`.
  2. **2ª Transação (Fase de retorno com `NOP = 0x3F`):** Mestre envia `{1'b0, 6'h3F, 1'b0, 32'h0}` (ou uma nova requisição encadeada em *pipeline*); a PHY captura `tx_data_hold` na 1ª borda de descida e desloca `8'h00` no cabeçalho seguido de `DATA[31:0]` em `spi_miso` nas bordas de descida `8..39`.

### 1.2 Mapa de Registradores Implementado (Seção 6)

| Endereço | Nome | Tipo | Implementação em `minisoc_spi_csr` |
| :---: | :--- | :---: | :--- |
| `0x00..0x03` | `KEY0..KEY3` | `R/W` | `key_reg[0..3]` $\to$ `o_cfg_key[127:0]` (`KEY0 = [127:96]`, ..., `KEY3 = [31:0]`). |
| `0x04..0x07` | `IV0..IV3` | `R/W` | `iv_reg[0..3]` $\to$ `o_cfg_iv[127:0]` (`IV0 = [127:96]`, ..., `IV3 = [31:0]`). |
| `0x08..0x09` | `COUNTER_HI / LO` | `R/W` | `{counter_hi_reg, counter_lo_reg}` $\to$ `o_cfg_counter[63:0]`. |
| `0x0A` | `NUM_BLOCKS` | `R/W` | `num_blocks_reg[31:0]` $\to$ `o_cfg_num_blocks` (`1..256` blocos). |
| `0x0B` | `AES_CONTROL` | `R/W` | `[4:2] MODE`, `[1] DECRYPT`, `[0] START` (*write-one-pulse*: pulsa `o_aes_start` por 1 ciclo de `clk` e retorna `0` na leitura). |
| `0x0C` | `AES_STATUS` | `R` | `{20'd0, i_aes_blocks_done[8:0], i_aes_error, i_aes_done, i_aes_busy}` (ignora escritas). |
| `0x0D` | `VERSION` | `R` | Constante `32'h0001_0000` (ignora escritas). |
| `0x0E` | `SYSTEM_CONTROL` | `R/W` | `[3:2] PLL_DIV_SEL`, `[1] PLL_ENABLE`, `[0] MEM_SEL_AES`. |
| `0x0F` | `SYSTEM_STATUS` | `R` | `{31'd0, i_pll_locked}` (ignora escritas). |
| `0x3F` | `NOP` | `-` | Ignorado pelo decodificador de escrita/leitura para retorno seguro de leitura SPI. |

---

## 2. Implementação do `minisoc_pll_mock` (Seção 4.1)

O módulo [`rtl/minisoc_pll/minisoc_pll_mock.sv`](../../rtl/minisoc_pll/minisoc_pll_mock.sv) implementa um modelo RTL sintetizável de integração (`LIM-PLL-01`) alimentado pela referência `i_clk` de **2 GHz**:

1. **Bloqueio em Estado Desabilitado (`REQ-PLL-01`):** Enquanto `i_enable == 0`, `o_locked` permanece em `0` e `o_sys_clk` permanece bloqueado em nível lógico `0`.
2. **Tempo de Travamento Pseudoaleatório:** Um LFSR de comprimento máximo de 8 bits ($x^8 + x^6 + x^5 + x^4 + 1$, semente `8'hA5`) sorteia `lock_target` no intervalo de **16 a 79 ciclos de `clk`**. Após `i_enable = 1` (ou alteração de `i_div_sel`), `lock_cnt` contabiliza os ciclos de referência antes de elevar `o_locked <= 1'b1`.
3. **Quatro Divisores Síncronos e Liberação *Glitch-Free*:**
   - `2'b00` (`/1` $\to$ **2.000 GHz**), `2'b01` (`/2` $\to$ **1.000 GHz**), `2'b10` (`/4` $\to$ **500 MHz**) e `2'b11` (`/8` $\to$ **250 MHz**).
   - Os habilitadores `en_div1` e `en_divn` são atualizados na fase baixa do clock (`negedge i_clk` e `div_clk_mux == 0`), e a troca de `div_sel_q` aguarda o fechamento completo dos *clock gates* (`!gates_open`), eliminando qualquer *glitch* ou pulso *runt* na habilitação, desabilitação ou troca dinâmica de divisor.

---

## 3. Verificação Dirigida (`tb/tb_minisoc_spi.sv`)

O testbench autoverificável [`tb/tb_minisoc_spi.sv`](../../tb/tb_minisoc_spi.sv) integra `minisoc_spi`, `minisoc_pll_mock` e `minisoc_memory`, sendo executado por:

```bash
make sim_spi
```

### Cobertura dos Critérios de Aceite (`163/163` Checks, `0` Erros)

| Suíte no Testbench | Critério Verificado | Resultado ([`tb/spi_simulation.log`](../../tb/spi_simulation.log)) |
| :--- | :--- | :---: |
| **1. Bootstrap & Reset** | Leitura via SPI dos 16 endereços CSR (`0x00..0x0F`) com PLL desligado (`PLL_LOCKED = 0`, `0` bordas em `sys_clk`); `VERSION == 0x0001_0000`. | **PASS** |
| **2. Escrita & Leitura R/W** | Escrita via SPI e releitura via SPI (`READ + NOP 0x3F` e *pipelined*) de **todos os 12 registradores R/W**: `KEY0..3`, `IV0..3`, `COUNTER_HI/LO`, `NUM_BLOCKS`, `AES_CONTROL` (máscara `[31:5]=0`) e `SYSTEM_CONTROL` (máscara `[31:4]=0`). | **PASS** |
| **3. Proteção Read-Only (`R`)** | Tentativas de escrita (`0xFFFF_FFFF` e `0x0000_0000`) sobre `AES_STATUS` (`0x0C`), `VERSION` (`0x0D`), `SYSTEM_STATUS` (`0x0F`), `NOP` (`0x3F`) e endereço não mapeado (`0x1A`), confirmando imutabilidade por releitura SPI. | **PASS** |
| **4. PLL nos 4 Divisores (Passos 8–9)** | Para `PLL_DIV_SEL` $\in \{`00` (/1), `01` (/2), `10` (/4), `11` (/8)\}$: desabilita $\to$ confirma `PLL_LOCKED=0` e `sys_clk=0` $\to$ habilita via SPI (Passo 8) $\to$ *polling* de `SYSTEM_STATUS` até `PLL_LOCKED=1` (Passo 9) $\to$ confirma latência LFSR (`44, 55, 52, 31` ciclos de `clk`) e mede `800, 400, 200, 100` bordas de `sys_clk` em `800` ciclos de `clk` + troca dinâmica `/8` $\to$ `/2` sem *glitch*. | **PASS** |
| **5. Handover & `START` W1P** | Escrita/leitura externa em `minisoc_memory` (`MEM_SEL_AES=0`), transferência `MEM_SEL_AES=1`, escrita de `START=1` gerando exatamente 1 pulso em `o_aes_start` com auto-limpeza para `0` na leitura de `AES_CONTROL`, e leitura de `AES_STATUS` (`DONE=1`, `BLOCKS_DONE=256`). | **PASS** |
| **6. Robustez de Protocolo** | Descarte seguro de *runt frames* abortados (`17` e `13` bits), *streaming* contínuo de 80 e 200 pulsos com `spi_cs_n=0` e imunidade total a tráfego com escravo desselecionado (`spi_cs_n=1`). | **PASS** |

---

## 4. Relatório de Lint e Justificativas Estruturais (`make lint`)

A verificação estática de código e lint foi executada com **Synopsys Vlogan (`X-2025.06-SP2_Full64`)** utilizando a flag estrita `+lint=all`:

```bash
make lint
```

- **Log de Lint RTL:** [`tb/lint.log`](../../tb/lint.log) — **`0` Erros, `0` Warnings**.
- **Log de Compilação + Lint com TB:** [`tb/compile_spi.log`](../../tb/compile_spi.log) — **`0` Erros, `0` Warnings**.

### Justificativa Técnica de Estruturas Específicas de Clock, Reset e CDC
Embora o compilador `vlogan +lint=all` reporte zero avisos, documentam-se abaixo as justificativas arquiteturais para regras estruturais típicas de ferramentas de CDC/DFT (como SpyGlass / VC Static):

1. **Reset Assíncrono por `posedge spi_cs_n` em `minisoc_spi_phy.sv`:**
   - *Justificativa:* O protocolo físico SPI exige que a desseleção do escravo (`spi_cs_n = 1`) reinicie imediatamente o contador de bits (`bit_cnt`) e silencie `spi_miso` mesmo com `spi_sclk` parado em `0`, garantindo descarte determinístico de frames incompletos (*runt frames*) e re-sincronismo de borda no início da próxima transação.
2. **Reset Assíncrono por `negedge rst_n` nos Registradores Fonte (`rx_frame_hold`, `req_toggle`) em `minisoc_spi_cdc.sv`:**
   - *Justificativa:* Durante o pulso de reset global (`rst_n = 0`), o mestre externo mantém `spi_sclk` parado em `0`. Caso `req_toggle` utilizasse reset síncrono a `spi_sclk`, permaneceria em `'X'` pós-reset e propagaria indeterminação para o sincronizador 2-FF do domínio ativo `clk` (2 GHz). Todos os demais registradores do subsistema (`minisoc_spi_csr`, destino de `minisoc_spi_cdc` e `minisoc_pll_mock`) utilizam **reset estritamente síncrono** para maximizar o QoR em SAED 32nm.
3. **Barramento Multi-Bit `rx_frame_hold[39:0]` na Fronteira CDC (`spi_sclk` $\to$ `clk`):**
   - *Justificativa:* Implementa o esquema clássico *Closed-Window Multi-Cycle Data-Hold + 2-FF Toggle Qualifier* (Seção 5.3). `rx_frame_hold` é atualizado exclusivamente no 40º `posedge spi_sclk` simultaneamente à inversão de `req_toggle`, permanecendo imutável por no mínimo 40 ciclos de `spi_sclk` ($\ge 1600\text{ ns} = 3200$ ciclos de `clk`), o que garante margem de estabilidade ordens de grandeza superior à latência de 2–3 ciclos (`1.0–1.5 ns`) do sincronizador de `req_toggle`.
4. **Amostragem em Borda de Descida (`negedge i_clk` / `negedge spi_sclk`):**
   - *Em `minisoc_spi_phy.sv`:* Exigência direta do padrão **SPI Mode 0** (`CPOL=0, CPHA=0`, Seção 5.1), onde `spi_miso` é atualizado na borda de descida para amostragem estável pelo mestre na borda de subida seguinte.
   - *Em `minisoc_pll_mock.sv`:* Os registradores `en_div1` e `en_divn` em `negedge i_clk` modelam o comportamento de uma célula *Integrated Clock Gating (ICG)*, garantindo que a habilitação e o bloqueio de `o_sys_clk` ocorram exclusivamente enquanto o clock está em nível lógico `0` (ausência de *glitches* de fase alta).
