FROM python:3.13-alpine
RUN apk add --no-cache tzdata
WORKDIR /app
COPY app.py meta.py ./
ENV FM_DB=/data/fm.db PORT=8000
VOLUME /data
EXPOSE 8000
CMD ["python","-u","app.py"]
