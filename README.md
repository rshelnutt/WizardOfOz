# Wizard of Oz

A [Windower 4](https://www.windower.net/) addon that solves the **Castle Oztroja Brass Statue** passcode automatically.

The Brass Statue puzzle asks you to speak **3 of a daily-rotating 10‑word pool** (in any order) to open a trap door. Wizard of Oz drives the whole interaction — targeting, the menu, entering each candidate word, and reading the statue's reply — to find the correct three and open the door, then remembers them so you can re‑open it instantly.

## Install

1. Clone or download into your Windower addons folder so the path is `Windower4/addons/woz/woz.lua` (the folder **must** be named `woz`):
   ```
   cd Windower4/addons
   git clone https://github.com/rshelnutt/wizardofoz.git woz
   ```
2. In game: `//lua load woz` — or add `lua load woz` to your init script to load it automatically.

## Use

Stand at the Brass Statue, then either click **`[Click To Start]`** on the on‑screen box or run **`//woz start`**.

- It works through the word pool, turning each found word green (Word 1 / 2 / 3).
- The third correct word opens the door and the run completes.
- Found words **persist** — click `[Click To Start]` (or `//woz start`) again to re‑open the door instantly using the known passwords.
- The **daily reset** is handled automatically: if a previously‑correct word stops advancing, it clears and re‑solves from scratch.

### On‑screen box
A single draggable box (its position is saved). While running it shows a `Running. . .` loader and a **`[Stop]`** control; **`[Reset]`** appears whenever at least one word is known. Click the controls directly.

### Commands

| Command | Action |
| --- | --- |
| `//woz start` | Start, or re‑run with the known passwords, at the statue |
| `//woz stop` | Stop the current run (the **Escape** key also stops everything) |
| `//woz reset` | Clear the found passwords |
| `//woz debug` | Toggle verbose in‑game output (default **off**) |
| `//woz show` / `//woz hide` | Show or hide the box |
| `//woz help` | Full help and credits |

## How it works

It targets the statue and opens its menu via injected packets, presses Enter to select **"All right"** (reaching the password screen), then puts each candidate word on the clipboard and pastes it (`windower.copy_to_clipboard` + the Windower `paste` command) so the **client submits its own real password packet**. The statue's reply drives the search: `0x05C` = correct/advance, `0x036` = incorrect, and a release with neither on the third word = the door opening.

## Disclaimer

Provided **as‑is**. Automation/injection tools carry inherent risk; use at your own discretion, on content and servers where it is permitted.

## Credits

**Regatz@Odin** (Blace@Ifrit) — GitHub [@rshelnutt](https://github.com/rshelnutt)

## License

BSD 3‑Clause — see [LICENSE](LICENSE).
