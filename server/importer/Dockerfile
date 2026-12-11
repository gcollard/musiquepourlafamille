FROM python:3.12-slim

# ffmpeg does the mp3 conversion yt-dlp asks for.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .

ENV PYTHONUNBUFFERED=1 \
    MUSIC_DIR=/music \
    NAVIDROME_URL=http://navidrome:4533
EXPOSE 4534
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "4534"]
