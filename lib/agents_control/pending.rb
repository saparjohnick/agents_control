# frozen_string_literal: true

module AgentsControl
  # Questions currently waiting for an answer.
  #
  # The thread serving the hook parks here until a human presses a
  # button in Telegram, or time runs out. This wait is exactly what
  # holds the agent blocked — that's the whole point of it.
  #
  # Held only in memory, and that's deliberate. If the daemon crashes,
  # the HTTP connection to the agent drops too: the agent gets a network
  # error, treats it as "no decision," and continues on its own. There's
  # nothing to restore after a restart — nobody's left waiting.
  class Pending
    Question = Struct.new(:id, :event, :asked_at, :mutex, :cv, :reply, :answered, keyword_init: true)

    def initialize
      @questions = {}
      @mutex = Mutex.new
    end

    # Register a question and wait for an answer.
    # Returns Reply.none if nobody answered in time.
    #
    # The block runs between registration and waiting: the message has
    # to be sent once the question's identifier is already known, but
    # before the thread goes to sleep. Otherwise the answer could arrive
    # before we start waiting for it.
    def ask(event, timeout:)
      question = register(event)

      begin
        yield(question.id) if block_given?
        wait_for_answer(question, timeout)
      ensure
        forget(question.id)
      end
    end

    def answer(id, reply)
      question = @mutex.synchronize { @questions[id] }
      return false unless question

      question.mutex.synchronize do
        return false if question.answered

        question.reply = reply
        question.answered = true
        question.cv.signal
      end
      true
    end

    def find(id) = @mutex.synchronize { @questions[id] }

    def all = @mutex.synchronize { @questions.values.dup }

    def size = @mutex.synchronize { @questions.size }

    private

    def wait_for_answer(question, timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f

      question.mutex.synchronize do
        until question.answered
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break unless remaining.positive?

          question.cv.wait(question.mutex, remaining)
        end

        question.reply || Reply.none
      end
    end

    def register(event)
      question = Question.new(
        id: SecureRandom.alphanumeric(8).downcase,
        event: event,
        asked_at: Time.now,
        mutex: Mutex.new,
        cv: ConditionVariable.new,
        answered: false
      )

      @mutex.synchronize { @questions[question.id] = question }
      question
    end

    def forget(id) = @mutex.synchronize { @questions.delete(id) }
  end
end
