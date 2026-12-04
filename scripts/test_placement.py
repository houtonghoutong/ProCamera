#!/usr/bin/env python3
"""
test_placement.py – 在电脑上调用同款构图 API Prompt，
把建议人像框画在图片上输出，方便调优 Prompt。

用法：
  pip install openai pillow
  python3 scripts/test_placement.py <图片路径> [--mock]

环境变量（可写入 .env 或直接 export）：
  OPENAI_API_KEY   = sk-...
  OPENAI_BASE_URL  = https://api.openai.com/v1   (可换成兼容地址)
  OPENAI_MODEL     = gpt-4o
"""

import argparse
import base64
import json
import os
import sys
from pathlib import Path

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    print("请先运行: pip install pillow")
    sys.exit(1)

# ---------------------------------------------------------------------------
PROMPT = """
你是一位专业摄影构图助手。请分析这张风景/场景照片，给出一个最佳的人像站位建议。
严格以 JSON 格式返回，不要包含任何其他文字：
{ "box": [x, y, width, height], "pose": "full_body" | "half_body" | "seated", "reason": "不超过15字的中文构图理由" }
坐标为 0~1 归一化比例（原点在左上角，x 向右，y 向下）。
根据画面内容选择合适的站位，避免遮挡主要景物，遵循三分法或黄金比例。
"""

MOCK_RESPONSE = {
    "box": [0.25, 0.10, 0.50, 0.80],
    "pose": "full_body",
    "reason": "三分法黄金构图（Mock）"
}
# ---------------------------------------------------------------------------


def encode_image(path: str) -> str:
    with open(path, "rb") as f:
        return base64.b64encode(f.read()).decode()


def call_api(image_path: str) -> dict:
    try:
        import openai
    except ImportError:
        print("请先运行: pip install openai")
        sys.exit(1)

    api_key  = os.getenv("OPENAI_API_KEY", "")
    base_url = os.getenv("OPENAI_BASE_URL", "https://api.openai.com/v1")
    model    = os.getenv("OPENAI_MODEL", "gpt-4o")

    if not api_key:
        print("⚠️  未设置 OPENAI_API_KEY，使用 Mock 数据")
        return MOCK_RESPONSE

    client = openai.OpenAI(api_key=api_key, base_url=base_url)
    b64 = encode_image(image_path)

    response = client.chat.completions.create(
        model=model,
        max_tokens=200,
        messages=[{
            "role": "user",
            "content": [
                {"type": "text", "text": PROMPT},
                {"type": "image_url",
                 "image_url": {"url": f"data:image/jpeg;base64,{b64}"}}
            ]
        }]
    )
    content = response.choices[0].message.content or ""
    # Extract JSON
    start = content.find("{")
    end   = content.rfind("}") + 1
    if start == -1 or end == 0:
        print("⚠️  模型未返回有效 JSON，使用 Mock")
        return MOCK_RESPONSE
    return json.loads(content[start:end])


def draw_result(image_path: str, result: dict, output_path: str):
    img = Image.open(image_path).convert("RGB")
    w, h = img.size
    draw = ImageDraw.Draw(img, "RGBA")

    box = result["box"]
    x  = int(box[0] * w)
    y  = int(box[1] * h)
    bw = int(box[2] * w)
    bh = int(box[3] * h)

    # Semi-transparent fill
    draw.rectangle([x, y, x + bw, y + bh], fill=(255, 255, 255, 60), outline=(255, 220, 0, 220), width=4)

    # Label
    label = f"{result.get('pose', '')}  {result.get('reason', '')}"
    try:
        font = ImageFont.truetype("/System/Library/Fonts/PingFang.ttc", size=max(16, h // 40))
    except Exception:
        font = ImageFont.load_default()

    draw.text((x + 6, y + 6), label, fill=(255, 230, 0, 230), font=font)

    img.save(output_path)
    print(f"✅ 已输出: {output_path}")
    print(f"   姿态: {result.get('pose')}")
    print(f"   理由: {result.get('reason')}")
    print(f"   框体: x={box[0]:.2f} y={box[1]:.2f} w={box[2]:.2f} h={box[3]:.2f}")


def main():
    parser = argparse.ArgumentParser(description="构图 API 测试脚本")
    parser.add_argument("image", help="输入图片路径（JPG/PNG）")
    parser.add_argument("--mock", action="store_true", help="强制使用 Mock，不调用 API")
    parser.add_argument("--output", default="", help="输出图片路径（默认 <原文件名>_result.jpg）")
    args = parser.parse_args()

    if not Path(args.image).exists():
        print(f"❌ 文件不存在: {args.image}")
        sys.exit(1)

    if args.mock:
        result = MOCK_RESPONSE
        print("ℹ️  使用 Mock 数据")
    else:
        result = call_api(args.image)

    out = args.output or str(Path(args.image).with_suffix("")) + "_result.jpg"
    draw_result(args.image, result, out)


if __name__ == "__main__":
    main()
