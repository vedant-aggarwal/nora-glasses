# Renders the 1024 px app icon: two lens shapes on a deep blue field.
from PIL import Image, ImageDraw
S = 1024
im = Image.new("RGB", (S, S), (14, 18, 38))
d = ImageDraw.Draw(im)
for y in range(S):  # soft vertical gradient
    t = y / S
    d.line([(0, y), (S, y)], fill=(int(14 + 20 * t), int(18 + 30 * t), int(38 + 60 * t)))
w, h, gap, cy = 330, 250, 70, 520
for x0 in (S // 2 - gap // 2 - w, S // 2 + gap // 2):
    d.rounded_rectangle([x0, cy - h // 2, x0 + w, cy + h // 2], radius=110, outline=(240, 244, 255), width=44)
d.arc([S // 2 - gap // 2 - 10, cy - 70, S // 2 + gap // 2 + 10, cy + 10], 200, 340, fill=(240, 244, 255), width=36)
d.ellipse([S // 2 - 34, 300 - 34, S // 2 + 34, 300 + 34], fill=(120, 200, 255))
im.save("App/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
