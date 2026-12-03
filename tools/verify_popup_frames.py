#!/usr/bin/env python3
"""Verify a simulator compositor recording of testSwitchingMangaWordsMasksThePreviousDefinitionWhileLookingUp.

Start 'xcrun simctl io <disposable-UDID> recordVideo --codec=h264 <recording.mov>' before the
XCTest, save xcodebuild output to a test log, then stop recording with Ctrl-C. Run this script
with the movie and log as arguments. Requires ffmpeg, ffprobe and Python 3. Use the original
recording, which contains the changed display frames at their native timestamps.
"""
import argparse
import json
import math
import re
import subprocess
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", type=Path)
    parser.add_argument("test_log", type=Path)
    args = parser.parse_args()
    match = re.search(r'SUI_POPUP_FRAME_REGIONS (\{[^\n]+\})', args.test_log.read_text())
    if not match:
        raise SystemExit("Missing the completed two-word XCTest's on-screen geometry")
    geometry = json.loads(match.group(1))
    sx, sy, sw, sh = geometry["screen"]
    width = 550
    height = round(width * sh / sw)
    scale = width / sw
    def pixels(rect):
        x, y, w, h = rect
        return (max(0, math.floor((x - sx) * scale)), max(0, math.floor((y - sy) * scale)),
                min(width, math.ceil((x + w - sx) * scale)), min(height, math.ceil((y + h - sy) * scale)))
    bubble = pixels(geometry["bubble"])
    cat, dog = pixels(geometry["catGloss"]), pixels(geometry["dogGloss"])
    gloss = (min(cat[0], dog[0]), min(cat[1], dog[1]), max(cat[2], dog[2]), max(cat[3], dog[3]))
    centers = {word: (geometry[word + "X"] - sx) * scale for word in ("cat", "dog")}
    def crop(frame, area):
        x, y, right, bottom = area
        return b"".join(frame[(row * width + x) * 3:(row * width + right) * 3] for row in range(y, bottom))
    times = [float(line.strip().strip(",")) for line in subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time",
        "-of", "csv=p=0", args.recording], text=True).splitlines() if line.strip().strip(",")]
    words = {"cat": [], "dog": []}
    # The fixture is portrait. CoreSimulator can put its starting orientation in the track
    # matrix when XCTest subsequently rotates the iPad; the encoded LCD pixels stay portrait.
    command = ["ffmpeg", "-v", "fatal", "-noautorotate", "-i", args.recording, "-vf", f"scale={width}:{height}",
               "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"]
    with subprocess.Popen(command, stdout=subprocess.PIPE) as decoder:
        for frame_number, timestamp in enumerate(times):
            frame = decoder.stdout.read(width * height * 3)
            if len(frame) != width * height * 3:
                raise SystemExit("Incomplete decoded frame")
            source = crop(frame, bubble)
            yellow = [i // 3 % (bubble[2] - bubble[0]) + bubble[0] for i in range(0, len(source), 3)
                      if source[i] > 210 and 145 < source[i + 1] < 248 and source[i + 2] < 90]
            if len(yellow) < 12:
                continue
            x = sum(yellow) / len(yellow)
            word = min(centers, key=lambda name: abs(centers[name] - x))
            if abs(x - centers[word]) > abs(centers["dog"] - centers["cat"]) * 0.35:
                continue
            rgb = crop(frame, gloss)
            gray = bytes((r + 2 * g + b) // 4 for r, g, b in zip(rgb[::3], rgb[1::3], rgb[2::3]))
            edge = sum(abs(a - b) for a, b in zip(gray, gray[1:]))
            words[word].append((frame_number, timestamp, gray, 255 - min(gray), edge))
        if decoder.wait():
            raise SystemExit("ffmpeg failed")
    def last_run(records):
        # The home screen or launch transition can share a fixture colour. Only the final
        # uninterrupted run of each actual source highlight belongs to the tested lookup.
        first = len(records) - 1
        while first > 0 and records[first - 1][0] == records[first][0] - 1:
            first -= 1
        return records[first:]
    words = {word: last_run(records) for word, records in words.items()}
    if any(not records for records in words.values()) or words["cat"][-1][0] >= words["dog"][0][0]:
        raise SystemExit("The expected ordered cat and dog highlights were not captured")
    references = {word: max(records, key=lambda item: item[4]) for word, records in words.items()}
    def distance(a, b):
        return sum(abs(x - y) for x, y in zip(a, b))
    for word, records in words.items():
        other = references["dog" if word == "cat" else "cat"][2]
        _, _, expected, contrast, edges = references[word]
        visible = [r for r in records if r[3] > 0.10 * contrast and r[4] > 0.025 * edges]
        if contrast < 120 or not visible:
            raise SystemExit(f"Missing readable {word} definition")
        # Every displayed frame after the first readable one must retain it while
        # this source remains selected. Blank gaps before a slow lookup are allowed.
        after_reveal = records[records.index(visible[0]):]
        for frame, _, sample, level, sharpness in after_reveal:
            if level < 0.80 * contrast or sharpness < 0.72 * edges:
                raise SystemExit(f"{word} definition faded or blurred in displayed frame {frame}")
            if distance(sample, expected) >= distance(sample, other):
                raise SystemExit(f"{word} highlight exposed the previous definition in displayed frame {frame}")
        delay = (visible[0][1] - records[0][1]) * 1000
        print(f"{word}: first visible definition frame {visible[0][0]}, {delay:.0f} ms after source highlight, "
              f"contrast {visible[0][3]}/{contrast}, {len(after_reveal)} displayed frames verified")


if __name__ == "__main__":
    main()
