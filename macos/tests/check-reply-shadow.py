"""Check a 2x crop of the falloff immediately below the reply box's lower rim."""
import sys
from PIL import Image

with Image.open(sys.argv[1]) as image:
    red = image.convert("RGB").getchannel("R")

max_step = 0
min_rise = 255
for x in range(red.width):
    column = [red.getpixel((x, y)) for y in range(red.height)]
    max_step = max(max_step, max(abs(b - a) for a, b in zip(column, column[1:])))
    min_rise = min(min_rise, column[-1] - column[0])
print(f"Largest adjacent step {max_step}, smallest total rise {min_rise}")
sys.exit(0 if max_step <= 2 and min_rise >= 5 else 1)
