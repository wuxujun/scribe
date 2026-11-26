import Foundation
import GRDB

/// Scribe 数据库迁移管理器。
///
/// 规则：迁移一经发布不可修改，只能追加新的迁移。
public struct ScribeStorageMigrator: Sendable {
    /// 迁移器实例。
    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        // v1: 初始表结构（AGENTS.md 第 4 节）
        migrator.registerMigration("v1_initial_schema") { db in
            try db.execute(sql: """
                CREATE TABLE sessions(
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    ended_at REAL,
                    engine TEXT NOT NULL,
                    audio_path TEXT,
                    summary TEXT
                );

                CREATE TABLE segments(
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                    speaker TEXT NOT NULL,
                    start REAL NOT NULL,
                    end REAL NOT NULL,
                    text TEXT NOT NULL,
                    is_final INTEGER NOT NULL,
                    confidence REAL
                );

                CREATE INDEX idx_segments_session_id ON segments(session_id);

                CREATE VIRTUAL TABLE segments_fts USING fts5(text, content='segments', content_rowid='rowid');

                CREATE TRIGGER segments_ai AFTER INSERT ON segments BEGIN
                    INSERT INTO segments_fts(rowid, text) VALUES (new.rowid, new.text);
                END;

                CREATE TRIGGER segments_ad AFTER DELETE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, text) VALUES('delete', old.rowid, old.text);
                END;

                CREATE TRIGGER segments_au AFTER UPDATE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, text) VALUES('delete', old.rowid, old.text);
                    INSERT INTO segments_fts(rowid, text) VALUES (new.rowid, new.text);
                END;

                CREATE TABLE hotwords(
                    id INTEGER PRIMARY KEY,
                    word TEXT UNIQUE NOT NULL,
                    weight REAL DEFAULT 1.0
                );

                CREATE TABLE settings(
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
            """)
        }

        // v2: 中文全文检索（D-3: unicode61 + CJK 按字分词方案）
        migrator.registerMigration("v2_cjk_fts") { db in
            // 1. 给 segments 表增加 cjk_text 存储列
            try db.execute(sql: "ALTER TABLE segments ADD COLUMN cjk_text TEXT;")

            // 2. 为已有数据填充 cjk_text 索引字段
            let rows = try Row.fetchAll(db, sql: "SELECT rowid, text FROM segments")
            for row in rows {
                let rowid: Int64 = row["rowid"]
                let text: String = row["text"]
                let tokenized = CJKTokenizer.tokenize(text)
                try db.execute(
                    sql: "UPDATE segments SET cjk_text = ? WHERE rowid = ?",
                    arguments: [tokenized, rowid]
                )
            }

            // 3. 删除 v1 旧触发器与旧 FTS 虚拟表
            try db.execute(sql: """
                DROP TRIGGER IF EXISTS segments_ai;
                DROP TRIGGER IF EXISTS segments_ad;
                DROP TRIGGER IF EXISTS segments_au;
                DROP TABLE IF EXISTS segments_fts;
            """)

            // 4. 重建 segments_fts 虚拟表与同步触发器
            try db.execute(sql: """
                CREATE VIRTUAL TABLE segments_fts USING fts5(
                    cjk_text,
                    content='segments',
                    content_rowid='rowid',
                    tokenize='unicode61'
                );

                CREATE TRIGGER segments_ai AFTER INSERT ON segments BEGIN
                    INSERT INTO segments_fts(rowid, cjk_text) VALUES (new.rowid, coalesce(new.cjk_text, new.text));
                END;

                CREATE TRIGGER segments_ad AFTER DELETE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, cjk_text) VALUES('delete', old.rowid, coalesce(old.cjk_text, old.text));
                END;

                CREATE TRIGGER segments_au AFTER UPDATE ON segments BEGIN
                    INSERT INTO segments_fts(segments_fts, rowid, cjk_text) VALUES('delete', old.rowid, coalesce(old.cjk_text, old.text));
                    INSERT INTO segments_fts(rowid, cjk_text) VALUES (new.rowid, coalesce(new.cjk_text, new.text));
                END;
            """)

            // 5. 将已有数据重新索引进 FTS
            try db.execute(sql: "INSERT INTO segments_fts(segments_fts) VALUES('rebuild');")
        }

        // v3: 为 sessions.ended_at 建立索引，加速崩溃恢复未完成会话查询（D-5）
        migrator.registerMigration("v3_sessions_ended_at_index") { db in
            try db.execute(sql: """
                CREATE INDEX idx_sessions_ended_at ON sessions(ended_at);
            """)
        }

        return migrator
    }

    /// 在给定的 DatabaseWriter 上应用所有未执行的迁移。
    public static func migrate(_ writer: any DatabaseWriter) throws {
        try migrator.migrate(writer)
    }
}
