def delete_manual_file(manual_id: int) -> bool:
  """Remove a manual file and all its lessons."""
  source_url = f"manual://{manual_id}"
  with get_connection() as conn:
    cur = conn.execute("DELETE FROM manual_files WHERE id = ?", (manual_id,))
    deleted = cur.rowcount > 0
    if deleted:
      removed_lessons = conn.execute(
          "DELETE FROM lessons WHERE source_url = ?", (source_url,)
      ).rowcount
      conn.execute(
          """
                INSERT INTO change_logs (source_url, added_count, removed_count, warnings_count)
                VALUES (?, 0, ?, 0)
                """,
          (source_url, removed_lessons),
      )
    conn.commit()
  return deleted
