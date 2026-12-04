"""Feedback API - application tier (Flask).

Reads database settings from environment variables so no credentials
live in source control. On EC2 they are supplied by /etc/flask.env
(written by Terraform user-data or by hand during the console build).
"""
import os

import pymysql
from flask import Flask, jsonify, request

app = Flask(__name__)

DB_CONFIG = {
    "host": os.environ.get("DB_HOST", "RDS-ENDPOINT"),
    "user": os.environ.get("DB_USER", "admin"),
    "password": os.environ.get("DB_PASSWORD", ""),
    "db": os.environ.get("DB_NAME", "feedbackdb"),
    "cursorclass": pymysql.cursors.DictCursor,
}


@app.route("/")
def health():
    return jsonify({"status": "Flask is running"})


@app.route("/submit", methods=["POST"])
def submit():
    data = request.get_json()
    conn = pymysql.connect(**DB_CONFIG)
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO feedback (name, email, feedback) VALUES (%s, %s, %s)",
            (data["name"], data["email"], data["feedback"]),
        )
    conn.commit()
    conn.close()
    return jsonify({"message": "Feedback submitted successfully!"})


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
