# Draws the AI ATC app icon (control tower + radio waves) at build time.
from PIL import Image, ImageDraw
S = 1024
im = Image.new("RGB", (S, S), (14, 22, 40))
d = ImageDraw.Draw(im)
cx, cy = 512, 330
for r in (120, 200, 280):
    d.arc([cx - r, cy - r, cx + r, cy + r], start=200, end=340, fill=(255, 140, 0), width=34)
d.polygon([(452, 520), (572, 520), (600, 900), (424, 900)], fill=(235, 240, 250))
d.polygon([(360, 400), (664, 400), (620, 520), (404, 520)], fill=(255, 140, 0))
d.rectangle([392, 430, 632, 480], fill=(30, 60, 110))
d.rectangle([340, 380, 684, 404], fill=(235, 240, 250))
d.ellipse([496, 300, 528, 332], fill=(255, 140, 0))
d.rectangle([508, 330, 516, 382], fill=(235, 240, 250))
im.save("AIATC/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
print("icon ok")
