package orm.selftest

import orm
import sqlite3
import task
from orm.sqlite3 import adapter as sqlite_adapter
from sync import Mutex

export main

EXPECTED = 32

class InstrumentationProbe:
  def init():
    @mutex = Mutex.new
    @started = 0
    @finished = 0
    @succeeded = 0
    @failed = 0
  def started(event):
    @mutex.synchronize:
      @started += 1
    event
  def finished(event):
    @mutex.synchronize:
      @finished += 1
      if event.status == :success:
        @succeeded += 1
      elif event.status == :error:
        @failed += 1
    event
  def snapshot():
    @mutex.synchronize:
      {started: @started, finished: @finished, succeeded: @succeeded, failed: @failed}

def check(score, cond):
  if cond:
    score + 1
  else:
    score

def signup_validations():
  orm.validate:
    expect(:email, email.present?, message: "must be present")
    expect(:password, password.present?, message: "must be present")
    expect(:password, 12 <= password.length <= 128, code: :length, message: "length must be between 12 and 128")

def signup_schema():
  orm.schema:
    attribute(:email, type: :text)
    attribute(:password, type: :text)

def signup_model():
  orm.tableless(name: :SignupForm,
    schema: signup_schema(),
    validations: signup_validations().validations)

def user_validations():
  orm.validate:
    expect(:email, email.present?, message: "must be present")
    expect(:age, age.absent? or age >= 0, code: :gte, message: "must be greater than or equal to 0")

def user_model():
  orm.model(name: :User,
    table: :users,
    expected_schema: orm.ExpectedSchema([
      orm.column(:id, type: :integer, primary_key: true, generated: true, db_type: "INTEGER"),
      orm.column(:email, type: :text, nullable: false, db_type: "TEXT"),
      orm.column(:age, type: :integer, nullable: true, default: null, db_type: "INTEGER")
    ]),
    validations: user_validations().validations)

def mismatched_user_model():
  orm.model(name: :User,
    table: :users,
    expected_schema: orm.ExpectedSchema([
      orm.column(:id, type: :integer, primary_key: true, generated: true),
      orm.column(:email, type: :text),
      orm.column(:missing, type: :text)
    ]))

class MacroSignup:
  use orm.tableless:
    schema:
      attribute(:email, type: :text)
      attribute(:password, type: :text)
    validate:
      expect(:email, email.present?, message: "must be present")
      expect(:password, password.length >= 12, code: :length, message: "length must be at least 12")

class MacroUser:
  use orm.model(table: :macro_users):
    expect_schema:
      column(:id, type: :integer, primary_key: true, generated: true, db_type: "INTEGER")
      column(:email, type: :text, nullable: false, db_type: "TEXT")
      column(:age, type: :integer, nullable: true, default: null, db_type: "INTEGER")
    validate:
      expect(:email, email.present?, message: "must be present")
      expect(:age, age.absent? or age >= 0, code: :gte, message: "must be greater than or equal to 0")

class InferredUser:
  use orm.model(table: :users)

class AuditLog:
  use orm.model

class LooseSignup:
  use orm.tableless:
    attribute(:email, type: :text)

def main():
  score = 0

  factory_calls = 0
  factory_model = signup_model()
  factory_model.set_record_factory! |attrs|:
    factory_calls += 1
    attrs
  score = check(score, factory_calls == 0)
  factory_record = factory_model.new(email: "factory@example.test")
  score = check(score, factory_calls == 1 and factory_record[:email] == "factory@example.test")

  query_output = io.Buffer.new
  query_logger = orm.QueryLogger(to: query_output, dynamic: true, leave: true, refresh: 0.01, color: false)
  parallel_queries = orm.Instrumentation([query_logger])
  first_query = task.spawn:
    parallel_queries.instrument(sqlite3.SqlExecution(:query, "SELECT first", [])):
      task.sleep(0.03)
      1
  second_query = task.spawn:
    parallel_queries.instrument(sqlite3.SqlExecution(:query, "UPDATE second", [])):
      task.sleep(0.03)
      2
  first_query.wait
  second_query.wait
  rendered_queries = query_output.to_str
  score = check(score, rendered_queries.contains?("SELECT first") and rendered_queries.contains?("UPDATE second") and rendered_queries.contains?("[v]") and rendered_queries.contains?("\u{1b}[2K"))

  caught_orm_error = false
  try:
    raise orm.SchemaError("schema failed")
  rescue Exception |e|:
    caught_orm_error = orm.OrmError === e
  score = check(score, caught_orm_error)

  loose_schema_rejected = false
  try:
    LooseSignup.model
  rescue Exception |e|:
    loose_schema_rejected = orm.OrmError === e and e.message.contains?("inside schema")
  score = check(score, loose_schema_rejected)

  Defaults = orm.tableless(:Defaults,
    schema: orm.AttributeSchema([orm.attribute(:value, default: "fallback")]))
  defaulted = Defaults()
  explicit_null = Defaults(value: null)
  score = check(score, defaulted[:value] == "fallback" and explicit_null[:value].absent?)
  score = check(score, AuditLog.model.table == "audit_logs")

  Signup = signup_model()
  invalid_form = Signup(email: "", password: "short")
  invalid_result = invalid_form.save
  invalid_errors = invalid_result.error.errors
  grouped_errors = invalid_errors.to_map
  score = check(score, invalid_result.err? and invalid_errors.count == 2 and grouped_errors[:email].count == 1 and grouped_errors[:password].count == 1)

  macro_invalid = MacroSignup(email: "", password: "short").save
  score = check(score, macro_invalid.err? and macro_invalid.error.errors.count == 2)
  macro_signup = MacroSignup.create(email: "ada@example.test", password: "correct horse").or_raise
  score = check(score, MacroSignup === macro_signup and macro_signup.persisted? and macro_signup.changed? == false)

  form = Signup({email: "ada@example.test", password: "correct horse"})
  snapshot = form.attributes
  snapshot[:email] = "detached@example.test"
  score = check(score, form.changed? == false and form.persisted? == false and form[:email] == "ada@example.test")
  form[:email] = "ada@sputnik.test"
  score = check(score, form.changed? and form.changes[:email][:after] == "ada@sputnik.test")
  saved_form = form.save.or_raise
  score = check(score, saved_form.persisted? and saved_form.changed? == false)

  sqlite3.memory |db|:
    db.exec("create table users(id integer primary key, email text not null, age integer)")
    db.exec("create table macro_users(id integer primary key, email text not null, age integer)")

    User = user_model()
    instrumentation_probe = InstrumentationProbe()
    db_instrumentation = orm.Instrumentation([instrumentation_probe])
    score = check(score, User.bind!(sqlite_adapter(db, instrumentation: db_instrumentation)).ok?)

    score = check(score, InferredUser.bind!(sqlite_adapter(db)).ok? and InferredUser.model.columns.count == 3)

    mismatch = mismatched_user_model().bind!(sqlite_adapter(db))
    score = check(score, mismatch.err? and mismatch.error.diff.missing.contains?(:missing))

    invalid = User({email: "", age: null}).save
    score = check(score, invalid.err? and invalid.error.errors.on(:email).count == 1)

    user = User.create(email: "ada@example.test", age: 36).or_raise
    score = check(score, user.persisted? and user[:id].present? and user.changed? == false)
    score = check(score, db.scalar("select count(*) from users") == 1)

    adults = User.where |query|:
      query.field(:age) >= 18
    adult_rows = adults.all.or_raise
    score = check(score, adult_rows.count == 1 and adult_rows[0][:email] == "ada@example.test")

    selected = User.where |query|:
      query.field(:age) >= 30
      $_.and_where(query.field(:email) == "ada@example.test")
    score = check(score, selected.first.or_raise[:id] == user[:id])

    chained = User.where({email: "ada@example.test"})
    chained = chained.where |query|:
      query.field(:age).one_of([35, 36])
    score = check(score, chained.all.or_raise.count == 1)

    user[:email] = "ada@sputnik.test"
    score = check(score, user.changed? and user.changes[:email][:after] == "ada@sputnik.test")
    user.save.or_raise
    score = check(score, db.get(:users, where: {id: user[:id]})[:email] == "ada@sputnik.test")

    found = User.find(user[:id]).or_raise
    score = check(score, found[:email] == "ada@sputnik.test" and found.persisted?)

    found.delete.or_raise
    score = check(score, db.scalar("select count(*) from users") == 0 and found.persisted? == false)

    score = check(score, MacroUser.bind!(sqlite_adapter(db)).ok?)
    macro_user = MacroUser.create(email: "macro@example.test", age: 5).or_raise
    score = check(score, MacroUser === macro_user and macro_user.persisted? and macro_user[:id].present?)
    macro_users = MacroUser.all.or_raise
    score = check(score, macro_users.count == 1 and MacroUser === macro_users[0])
    macro_user[:age] = 6
    reloaded_macro_user = MacroUser.get(where: {id: macro_user[:id]}).or_raise
    macro_user.save.or_raise
    score = check(score, MacroUser === reloaded_macro_user and db.get(:macro_users, where: {id: macro_user[:id]})[:age] == 6)

    query_failed = false
    try:
      db.query("select * from table_that_does_not_exist")
    rescue Sqlite3.Error |error|:
      query_failed = true
    score = check(score, query_failed)

    instrumentation_counts = instrumentation_probe.snapshot
    score = check(score, instrumentation_counts[:started] == instrumentation_counts[:finished] and instrumentation_counts[:succeeded] > 0 and instrumentation_counts[:failed] == 1)

  score
