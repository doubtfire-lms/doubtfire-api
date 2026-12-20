require 'test_helper'
require './lib/helpers/database_populator'

class DatabasePopulatorTest < ActiveSupport::TestCase
  setup do
    @profile = {
      first_name: 'Robin',
      last_name: 'Example',
      role_id: Role.student_id,
      email: 'seed.student@example.org',
      username: 'seed_student'
    }
  end

  test 'local seed users can sign in with the development password' do
    user = DatabasePopulator.create_user!(@profile).reload

    assert user.authenticate?('password')
    assert_not_equal 'password', user.encrypted_password
  end

  test 'seed users outside development and test reject the development password' do
    user = Rails.env.stub(:local?, false) { DatabasePopulator.create_user!(@profile) }

    assert_not_empty user.reload.encrypted_password
    assert_not user.authenticate?('password')
  end

  test 'AAF seed users have no local password' do
    user = AuthenticationHelpers.stub(:aaf_auth?, true) { DatabasePopulator.create_user!(@profile) }

    assert_empty user.reload.encrypted_password
  end
end
