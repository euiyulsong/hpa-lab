FROM python:3.12-slim
WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY main.py entrypoint.sh ./
RUN chmod +x entrypoint.sh
ENV WORKERS=5
EXPOSE 8000
ENTRYPOINT ["./entrypoint.sh"]
