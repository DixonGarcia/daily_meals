require "rails_helper"

RSpec.describe ProfileSaveClaimGuard do
  subject(:guard) { described_class.new }

  let(:pending_suggestion) do
    [
      {
        "id" => "psug-allergy001",
        "kind" => "allergy",
        "text" => "camarón",
        "formatted_line" => "Alergia: camarón",
        "status" => "pending"
      }
    ]
  end

  let(:pending_notice) { I18n.t("ai_chat_sessions.profile_suggestions.pending_confirmation_notice") }
  let(:not_saved_notice) { I18n.t("ai_chat_sessions.profile_suggestions.not_saved_notice") }

  describe "#sanitize" do
    context "when the reply contains false save claims with pending profile_suggestions" do
      [
        "He guardado la alergia al camarón en tu perfil.",
        "Guardé tu alergia al maní en el perfil de dieta.",
        "Agregué la alergia a los mariscos a tu perfil.",
        "Añadí la alergia al gluten en tu perfil del hogar.",
        "Registré la alergia al camarón.",
        "Quedó guardada la alergia al camarón en tu perfil.",
        "Se guardó tu alergia al camarón en el perfil.",
        "Se ha guardado la alergia al camarón en tu perfil.",
        "Ya guardé la alergia al camarón en tu perfil.",
        "Actualicé tu perfil de dieta con la alergia al camarón.",
        "He guardado que no les gusta el pollo con huesos en tu perfil.",
        "Agregué que no nos gusta el cilantro a tu perfil de dieta.",
        "He guardado tu preferencia de preparación (pescado al horno o frito) en tu perfil.",
        "Se agregó tu preferencia de preparación a tu perfil de dieta.",
        "HE GUARDADO la alergia al camaron en tu perfil.",
        "Guarde la alergia al camarón en tu perfil.",
        "Anadi la alergia al mani a tu perfil."
      ].each do |claim|
        it "strips #{claim.inspect} and returns pending_confirmation_notice" do
          result = guard.sanitize(claim, profile_suggestions: pending_suggestion)

          expect(result).to eq(pending_notice)
          expect(result.downcase).not_to match(/\b(?:he guardado|guard[eé]|agregu[eé]|a[nñ]ad[ií]|registr[eé]|actualic[eé]|qued[oó] guardad[ao]|se guard[oó]|se ha guardado|se agreg[oó])\b/)
        end
      end
    end

    context "when the reply contains false save claims without pending profile_suggestions" do
      it "strips the false claim and returns not_saved_notice" do
        result = guard.sanitize("He guardado la alergia al camarón en tu perfil.", profile_suggestions: [])

        expect(result).to eq(not_saved_notice)
        expect(result).not_to include("He guardado")
      end
    end

    context "when the reply mixes valid proposal/exception text with a false save claim" do
      it "preserves valid sentences and replaces only the false save claim with pending_confirmation_notice" do
        reply = "Listo, propongo Pollo a la plancha para el almuerzo del Martes 15 dic y dejé la cena del Sábado 19 dic como Fuera de casa. He guardado la alergia al camarón en tu perfil."

        result = guard.sanitize(reply, profile_suggestions: pending_suggestion)

        expect(result).to include("Listo, propongo Pollo a la plancha para el almuerzo del Martes 15 dic y dejé la cena del Sábado 19 dic como Fuera de casa.")
        expect(result).not_to include("He guardado")
        expect(result).to include(pending_notice)
      end

      it "preserves valid lines in a multi-line reply and strips only the offending line" do
        reply = [
          "Aquí tienes los cambios:",
          "- Martes 15 dic (Almuerzo): Pollo a la plancha.",
          "- Sábado 19 dic (Cena): Fuera de casa.",
          "- He guardado la alergia al camarón en tu perfil."
        ].join("\n")

        result = guard.sanitize(reply, profile_suggestions: pending_suggestion)

        expect(result).to include("Aquí tienes los cambios:")
        expect(result).to include("- Martes 15 dic (Almuerzo): Pollo a la plancha.")
        expect(result).to include("- Sábado 19 dic (Cena): Fuera de casa.")
        expect(result).not_to include("He guardado")
        expect(result).to include(pending_notice)
      end

      it "keeps the valid left clause when a single sentence joins a proposal and a save claim with 'y'" do
        reply = "Propongo pollo a la plancha para el Martes 15 dic y he guardado la alergia al camarón en tu perfil."

        result = guard.sanitize(reply, profile_suggestions: pending_suggestion)

        expect(result).to include("Propongo pollo a la plancha para el Martes 15 dic.")
        expect(result).not_to include("he guardado")
        expect(result).to include(pending_notice)
      end

      it "keeps the valid left clause when separated by a semicolon" do
        reply = "Propongo pollo a la plancha para el Martes 15 dic; también guardé la alergia al camarón en tu perfil."

        result = guard.sanitize(reply, profile_suggestions: pending_suggestion)

        expect(result).to include("Propongo pollo a la plancha para el Martes 15 dic.")
        expect(result).not_to include("guardé")
        expect(result).to include(pending_notice)
      end
    end

    context "when the reply contains no false save claims (false-positive protection)" do
      [
        "Anoté que el sábado en la cena comen fuera.",
        "Dejé anotado que esta semana no quieren cerdo.",
        "Registré que el viernes piden pizza.",
        "Agregué pollo a la plancha al almuerzo del Martes 15 dic.",
        "La alergia al camarón ya está en tu perfil.",
        "Como ya tienes registrada la alergia al camarón en tu perfil, evité ese plato.",
        "Tu perfil de dieta ya incluye esa alergia.",
        "Detecté la alergia al camarón; confírmala en la tarjeta de abajo para guardarla en tu perfil.",
        "Aún no la he guardado en tu perfil; toca «Sí, guardar» en la tarjeta.",
        "¿Quieres que la guarde en tu perfil?"
      ].each do |safe_reply|
        it "leaves #{safe_reply.inspect} untouched" do
          result = guard.sanitize(safe_reply, profile_suggestions: pending_suggestion)

          expect(result).to eq(safe_reply)
        end
      end
    end

    context "idempotency and edge cases" do
      it "is idempotent when called twice on a sanitized reply" do
        reply = "Propongo pollo a la plancha para el Martes 15 dic. He guardado la alergia al camarón en tu perfil."

        first_pass = guard.sanitize(reply, profile_suggestions: pending_suggestion)
        second_pass = guard.sanitize(first_pass, profile_suggestions: pending_suggestion)

        expect(second_pass).to eq(first_pass)
        expect(second_pass.scan(pending_notice).size).to eq(1)
      end

      it "returns an empty string for nil or blank replies" do
        expect(guard.sanitize(nil, profile_suggestions: pending_suggestion)).to eq("")
        expect(guard.sanitize("   ", profile_suggestions: pending_suggestion)).to eq("")
      end
    end
  end
end
