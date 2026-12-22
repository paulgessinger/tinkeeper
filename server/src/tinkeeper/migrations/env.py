"""Run by Alembic, always from ``tinkeeper.db``, which passes the connection."""

from alembic import context

from tinkeeper.schema import metadata

context.configure(
    connection=context.config.attributes["connection"],
    target_metadata=metadata,
    render_as_batch=True,
    transactional_ddl=True,
    user_module_prefix="schema.",
)
context.run_migrations()
