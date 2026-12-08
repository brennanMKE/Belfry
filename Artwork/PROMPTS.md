# Artwork prompts

Generated with the Codex CLI (v0.174.0) built-in image generation tool (`image_generation`
feature), using Batty's icon as a style reference. Run from the repository root.

## AppIcon.png (1024x1024)

Reference: `../Batty/Artwork/AppIcon-glow2.png`. Codex generated 1254x1254 and resized to 1024x1024
with `sips -z 1024 1024`.

```bash
codex exec --skip-git-repo-check -s workspace-write \
  -i ../Batty/Artwork/AppIcon-glow2.png - < icon-prompt.txt
```

```text
Use your image generation tool to create ONE square 1024x1024 macOS app icon for "Belfry", then save the generated PNG to ./Artwork/AppIcon.png (copy it from wherever the tool writes it; create the folder if needed). Do not edit any other file.

Belfry is a sibling of Batty, a macOS terminal multiplexer whose icon is attached for reference. Belfry serves terminals over a secure, key-pinned network connection so one Mac can reach another Mac's terminals. A belfry is the bell tower where the bats live. The icon must be an original design but clearly from the same family as the attached Batty icon.

Match the Batty icon style exactly:
- macOS Big Sur+ rounded-square (squircle) icon shape filling the canvas, with a thick brushed-silver / chrome metallic bezel, a thin black inner ring, then a glossy glass screen inset.
- The screen is deep royal/cobalt blue (#0A1F6B to #1E4BD8), darker navy at the top corners and brighter electric blue glowing toward the bottom, with a subtle fine dot-grid (halftone LED/CRT pixel) texture and a soft glassy highlight along the top-left edge.
- Artwork on the screen is neon-tube line art: shapes outlined with a glowing light-blue stroke (#7FC4FF) with a white-hot core and a soft blue bloom/outer glow, filled with semi-transparent brighter blue. Clean, bold, flat-ish vector silhouettes, no fine detail, readable at 32px.
- White glowing rounded terminal prompt glyph ">_" in the same style as Batty.

Belfry content: a bold, simple neon-outlined silhouette of a bell tower (belfry) — a tall tower with a pointed spire roof and an arched open belfry window holding a bell — centered on the screen. A small neon bat with outstretched wings flies near or perches at the top of the spire (same bat silhouette style as Batty: pointed ears, scalloped wings). Inside the tower's lower arched doorway or window, place the white glowing ">_" prompt. Add a hint of network: two or three thin concentric neon arcs (like signal/broadcast waves) radiating from the bell on both sides, as if the bell is broadcasting.

No text or letters other than ">_". No background outside the icon other than plain black or transparent. Centered, symmetric, high contrast, polished, glossy, professional macOS app icon.
```

## readme-banner.png (1280x640)

References: `../Batty/Artwork/AppIcon-glow2.png` and `Artwork/AppIcon.png`. Codex generated
1774x887 as `Artwork/readme-banner-raw.png`, resized with
`sips -z 640 1280 Artwork/readme-banner-raw.png --out Artwork/readme-banner.png`.

```bash
codex exec --skip-git-repo-check -s workspace-write \
  -i ../Batty/Artwork/AppIcon-glow2.png -i Artwork/AppIcon.png - < banner-prompt.txt
```

```text
Use your image generation tool to create ONE wide landscape banner image (2:1 aspect ratio, or the widest landscape size available) for the top of the README of "Belfry", then save the generated PNG to ./Artwork/readme-banner-raw.png (copy it from wherever the tool writes it). Do not edit any other file.

Two images are attached: the Batty app icon and the Belfry app icon. The banner must clearly belong to the same family and use the exact same visual style as the Belfry icon:
- Background: deep royal/cobalt blue (#0A1F6B to #1E4BD8) glossy glass screen, darker navy at the top and edges, brighter electric blue glow toward the bottom center, with a subtle fine dot-grid (halftone LED/CRT pixel) texture across the whole banner. No metal bezel or rounded-square frame: the banner is a full-bleed screen.
- All artwork is neon-tube line art: shapes outlined with a glowing light-blue stroke (#7FC4FF) with a white-hot core and a soft blue bloom, filled with semi-transparent brighter blue. Bold, clean, flat-ish vector silhouettes.

Composition, left to right: on the left third, the Belfry bell tower from the icon (pointed spire roof, arched belfry opening with a bell, arched lower doorway showing a white glowing ">_" prompt), with two or three neon bats with outstretched scalloped wings flying out of the belfry and circling the spire. Concentric neon broadcast arcs radiate from the bell. On the right, a glowing neon wordmark "Belfry" in a clean, bold, rounded sans-serif, spelled exactly B-e-l-f-r-y, white-hot core with blue neon glow. Beneath the tower, faint thin neon network lines with small glowing nodes link the tower to a small neon laptop/terminal window outline at the far right edge, suggesting one Mac reaching another's terminal.

Plenty of dark negative space, uncluttered, symmetric balance, polished and professional. The only text is the word "Belfry" and the ">_" prompt; no other letters, captions or watermarks.
```
