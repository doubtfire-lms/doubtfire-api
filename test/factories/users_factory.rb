require 'faker'

FactoryBot.define do
  factory :user do
    first_name  { Faker::Name.first_name }
    last_name   { Faker::Name.last_name }
    username    { "factory-#{Faker::Internet.unique.username}" }
    email       { Faker::Internet.unique.email }
    # User#password= runs bcrypt directly. Hash the common test password once,
    # leaving explicit password overrides to the real setter.
    if Rails.env.test?
      default_password_digest = nil
      encrypted_password { default_password_digest ||= BCrypt::Password.create('password').to_s.freeze }
    else
      password { 'password' }
    end
    role        { Role.student }
    student_id  { Faker::Number.number(digits: 7) }

    before(:create) do |user, _eval|
      user.username = "#{user.username}-#{rand(1000)}" while User.where(username: user.username).count > 0

      user.student_id = user.student_id.to_i + 1 while User.where(student_id: user.student_id).count > 0

      # Faker only dedupes within a run, so a seeded database can already hold
      # the address it hands out.
      user.email = "#{rand(1000)}-#{user.email}" while User.where(email: user.email).count > 0
    end

    trait :student do
      transient do
        enrol_in { 0 } # Number of units to enrol into
      end

      after(:create) do |user, eval|
        eval.enrol_in.times do
          unit = FactoryBot.create(:unit, with_students: false, campus_count: 1, tutorials: 1, stream_count: 0, task_count: 0)
          campus = unit.tutorials.first.campus
          unit.enrol_student(user, campus)
        end
      end
    end

    trait :tutor do
      role { Role.tutor }
    end

    trait :admin do
      role { Role.admin }
    end

    trait :convenor do
      role { Role.convenor }
    end

    trait :auditor do
      role { Role.auditor }
    end
  end
end
