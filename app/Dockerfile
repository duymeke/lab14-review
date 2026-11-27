FROM python:3.12-slim
RUN pip install --no-cache-dir psycopg2-binary==2.9.9 \
 && useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin app
WORKDIR /app
COPY app.py writer.py ./
USER app
EXPOSE 8000
CMD ["python", "-u", "app.py"]
