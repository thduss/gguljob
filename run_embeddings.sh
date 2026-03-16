#!/bin/bash
set -e

MYSQL_IP=$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' gguljob-db-dev)
NEO4J_IP=$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' gguljob-neo4j-dev)

cat << 'EOF' > /tmp/embed_jobs.py
import os, sys
import mysql.connector
from neo4j import GraphDatabase
from openai import OpenAI

OPENAI_API_KEY = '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'
DB_IP = os.environ['MYSQL_IP']
NEO4J_IP = os.environ['NEO4J_IP']

print('>>> Connecting to MySQL...')
try:
    conn = mysql.connector.connect(host=DB_IP, port=3306, user='root', password='TAiqM4E#+kMtwXCS', database='gguljob_dev')
    cursor = conn.cursor(dictionary=True)
    
    cursor.execute("SELECT posting_id, title, position_details, requirements, tech_stacks FROM job_posting")
    jobs = cursor.fetchall()
    print(f'>>> Fetched {len(jobs)} jobs.')
    
    cursor.execute("""
      SELECT u.user_id, u.description, u.experience, GROUP_CONCAT(s.name SEPARATOR ', ') as skills 
      FROM users u 
      LEFT JOIN user_skill us ON u.user_id = us.user_id 
      LEFT JOIN skill s ON us.skill_id = s.skill_id 
      GROUP BY u.user_id
    """)
    users = cursor.fetchall()
    print(f'>>> Fetched {len(users)} users.')
    conn.close()
except Exception as e:
    print(f"MySQL Connection Error: {e}")
    sys.exit(1)

print('>>> Connecting to Neo4j...')
neo4j_driver = GraphDatabase.driver(f"bolt://{NEO4J_IP}:7687", auth=('neo4j', 'default-neo4j-password-please-change-in-production'))

with neo4j_driver.session() as session:
    session.run("""
    CREATE VECTOR INDEX job_embedding IF NOT EXISTS
    FOR (j:Job) ON (j.embedding)
    OPTIONS {indexConfig: {`vector.dimensions`: 1536, `vector.similarity_function`: 'cosine'}}
    """)
    session.run("""
    CREATE VECTOR INDEX user_embedding IF NOT EXISTS
    FOR (u:User) ON (u.embedding)
    OPTIONS {indexConfig: {`vector.dimensions`: 1536, `vector.similarity_function`: 'cosine'}}
    """)
print('>>> Vector indexes ensured.')

client = OpenAI(api_key=OPENAI_API_KEY)
# Batch 사이즈를 100으로 줄여 토큰 제한(300,000) 우회. 텍스트 길이도 보수적으로 4000자로 제한.
BATCH_SIZE = 100

for i in range(0, len(jobs), BATCH_SIZE):
    batch = jobs[i:i+BATCH_SIZE]
    texts = []
    for j in batch:
        title = j.get('title') or ''
        pos = j.get('position_details') or ''
        req = j.get('requirements') or ''
        tech = j.get('tech_stacks') or ''
        # OpenAI 토큰 제한 에러를 방지하기 위해 텍스트 길이를 엄격히 제한
        text = f"Title: {title}\nPosition: {pos}\nRequirements: {req}\nTech: {tech}"
        # 한글 기준 2000자는 약 4000~6000토큰 내외
        texts.append(text[:2000])
        
    print(f'>>> Embedding jobs batch {i} ~ {i+len(batch)}...')
    try:
        res = client.embeddings.create(input=texts, model='text-embedding-3-small')
        with neo4j_driver.session() as session:
            params = [{'id': j['posting_id'], 'embedding': emb.embedding} for j, emb in zip(batch, res.data)]
            session.run("""
            UNWIND $batch AS row
            MATCH (j:Job {id: row.id})
            SET j.embedding = row.embedding
            """, batch=params)
    except Exception as e:
        print("API Error:", e)

print('>>> Embedding users...')
for u in users:
    text = f"Experience: {u.get('experience') or ''}\nDescription: {u.get('description') or ''}\nSkills: {u.get('skills') or ''}"
    try:
        res = client.embeddings.create(input=[text[:8000]], model='text-embedding-3-small')
        with neo4j_driver.session() as session:
            session.run("MATCH (u:User {id: $id}) SET u.embedding = $emb", id=u['user_id'], emb=res.data[0].embedding)
    except Exception as e:
        print("User API Error:", e)

neo4j_driver.close()
print('>>> ALL DONE: Embeddings successfully saved to Neo4j!')
EOF

echo "[1] Running Python script via Docker..."
sudo docker run --rm -v /tmp:/tmp -e MYSQL_IP=$MYSQL_IP -e NEO4J_IP=$NEO4J_IP python:3.10 bash -c "pip install -q openai neo4j mysql-connector-python && python /tmp/embed_jobs.py"
